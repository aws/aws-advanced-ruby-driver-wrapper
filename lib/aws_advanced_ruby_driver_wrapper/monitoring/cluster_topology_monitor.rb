# frozen_string_literal: true

#  Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
#
#  Licensed under the Apache License, Version 2.0 (the "License").
#  You may not use this file except in compliance with the License.
#  You may obtain a copy of the License at
#
#  http://www.apache.org/licenses/LICENSE-2.0
#
#  Unless required by applicable law or agreed to in writing, software
#  distributed under the License is distributed on an "AS IS" BASIS,
#  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
#  See the License for the specific language governing permissions and
#  limitations under the License.

require_relative 'monitor'
require_relative 'monitor_connection'
require_relative '../host/host_role'
require_relative '../host/host_availability'
require_relative '../utils/events/monitor_reset_event'
require_relative '../utils/rds_utils'
require_relative '../property_definition'
require 'timeout'

module AwsAdvancedRubyDriverWrapper
  module Monitoring
    # Continuously monitors cluster topology, caches it in StorageService, and provides
    # fast writer re-discovery during failover via parallel host probing (panic mode).
    class ClusterTopologyMonitor < Monitor
      TERMINATION_TIMEOUT_SEC = 30.0
      HIGH_REFRESH_DURATION_SEC = 30.0
      STABLE_TOPOLOGIES_DURATION_SEC = 15.0
      TOPOLOGY_CACHE_NAME = :topology
      INSTANCE_MONITOR_SLEEP_SEC = 0.1
      INITIAL_BACKOFF_SEC = 0.1
      MAX_BACKOFF_SEC = 10
      # How long close_instance_monitors waits for instance monitor threads to stop.
      INSTANCE_MONITOR_JOIN_TIMEOUT_SEC = 10.0
      # How long it then waits for killed threads to run their ensure blocks.
      STRAGGLER_KILL_JOIN_TIMEOUT_SEC = 5.0

      # @param service_container [Services::ServiceContainer]
      # @param cluster_id [String]
      # @param instance_template [Host::HostInfo]
      # @param topology_utils [Object] responds to #query_topology, #writer_instance?
      # @param monitoring_driver_props [Hash] driver props with prefixed driver overrides merged in
      # @param monitoring_wrapper_props [Hash] wrapper prop overrides extracted from prefixed props
      def initialize(
        service_container:,
        cluster_id:,
        instance_template:,
        topology_utils:,
        monitoring_driver_props:,
        monitoring_wrapper_props: {}
      )
        super(termination_timeout_sec: TERMINATION_TIMEOUT_SEC)

        @service_container = service_container
        @cluster_id = cluster_id
        @instance_template = instance_template
        @topology_utils = topology_utils
        @monitoring_driver_props = monitoring_driver_props
        @monitoring_wrapper_props = monitoring_wrapper_props

        # Apply default socket/connect timeouts for monitoring connections if not set by user.
        service_container.dialect_service.driver_dialect.apply_monitoring_defaults(@monitoring_driver_props)

        props = service_container.connection_service.wrapper_props
        @refresh_rate_sec = PropertyDefinition::CLUSTER_TOPOLOGY_REFRESH_RATE_SEC.get_float(props)
        @high_refresh_rate_sec = PropertyDefinition::CLUSTER_TOPOLOGY_HIGH_REFRESH_RATE_SEC.get_float(props)
        @max_instance_monitors = PropertyDefinition::CLUSTER_TOPOLOGY_MAX_INSTANCE_MONITORS.get_int(props)

        @monitoring_connection = MonitorConnection.new(service_container.dialect_service.driver_dialect)
        # Lock order: the only nesting is @monitoring_conn_lock -> @topology_mutex. @instance_monitors_lock,
        # @writer_handoff_lock and @panic_mutex are leaf locks: hold no other lock, join no thread and run no query
        # while holding one.
        @monitoring_conn_lock = Mutex.new
        @writer_info = nil
        @verified_writer = false
        @high_refresh_end_time = 0

        @topology_mutex = Mutex.new
        @topology_cv = ConditionVariable.new
        @update_requested = false

        @instance_monitors = Concurrent::Map.new # { host_string => Thread }
        @instance_monitor_connections = Concurrent::Map.new # { host_string => raw connection }
        @instance_monitors_stop = Concurrent::AtomicBoolean.new(false)
        @instance_monitors_lock = Mutex.new
        # Guards the writer connection and host published by claim_writer?.
        @writer_handoff_lock = Mutex.new
        @instance_monitors_writer_conn = MonitorConnection.new(service_container.dialect_service.driver_dialect)
        @panic_mutex = Mutex.new
        @instance_monitors_writer_info = nil
        @instance_monitor_topologies = {}
        # Tracks whether all instance monitors have completed at least one work cycle, even if an error occurs.
        # This guards against concluding all instance monitor topologies are stable before all of them have initialized.
        @completed_one_cycle = {}
        @latest_topology = nil
        @stable_start_time = 0
      end

      # Forces a topology refresh, ignoring any cached topology. Blocks until updated or raises on timeout.
      # @param verify_writer [Boolean] if true, enters panic mode to re-verify the writer.
      # @param timeout_sec [Float] max time in seconds to wait for the update.
      # @return [Array<Host::HostInfo>] the updated topology.
      # @raise [Timeout::Error] if the topology is not updated within timeout_sec.
      def force_refresh(verify_writer, timeout_sec)
        if verify_writer
          if @monitoring_conn_lock.try_lock
            # Monitoring thread is not mid-query; safe to close the connection.
            begin
              @monitoring_connection.set(nil)
            ensure
              @monitoring_conn_lock.unlock
            end
          else
            # Monitoring thread is mid-query. Detach without closing — the monitoring thread will close the
            # connection after its query completes (via read_timeout for MySQL or pg_query_timeout_sec for PG).
            @monitoring_connection.set(nil, close_old: false)
          end
          @verified_writer = false
        end

        wait_for_topology_update(timeout_sec, verify_writer)
      end

      # Event subscriber callback.
      # @param event [Object]
      def process_event(event)
        return unless event.is_a?(Utils::Events::MonitorResetEvent)
        return unless event.cluster_id == @cluster_id

        reset!
      end

      def close
        close_instance_monitors
        @monitoring_conn_lock.synchronize { @monitoring_connection.close }
        @instance_monitors_writer_conn.close
      end

      def abandon_connections
        @monitoring_connection.abandon
        @instance_monitors_writer_conn.abandon
        driver_dialect = @service_container.dialect_service.driver_dialect
        @instance_monitor_connections.keys.each do |host| # rubocop:disable Style/HashEachMethods
          # delete returns the connection to exactly one caller, so it is abandoned at most once.
          conn = @instance_monitor_connections.delete(host)
          driver_dialect.abandon_connection(conn) if conn
        end
      end

      private

      # Main monitoring loop.
      def monitor
        event_publisher.subscribe(self, Set[Utils::Events::MonitorResetEvent])
        logger.debug("[#{@cluster_id}] Started cluster topology monitor")

        until stopped?
          update_activity

          if panic_mode?
            run_panic_mode_iteration
          else
            run_regular_mode_iteration
          end
        end
      ensure
        close_instance_monitors
        @monitoring_conn_lock.synchronize { @monitoring_connection.close }
        @instance_monitors_writer_conn.close
        event_publisher.unsubscribe(self, Set[Utils::Events::MonitorResetEvent])
        logger.debug("[#{@cluster_id}] Stopped cluster topology monitor")
      end

      # --- Mode determination ---

      def panic_mode?
        @monitoring_connection.get.nil? || !@verified_writer
      end

      # --- Regular mode ---

      def run_regular_mode_iteration
        close_instance_monitors unless instance_monitors_empty?

        conn = nil
        hosts = nil

        # Hold the lock while reading and querying so force_refresh and reset! cannot close this connection.
        @monitoring_conn_lock.synchronize do
          conn = @monitoring_connection.get
          hosts = fetch_topology_and_update_cache(conn)
        end

        # After releasing the lock, check if force_refresh detached this connection while
        # we were querying (set it to nil with close_old: false). If so, we must close it
        # since we're the only thread that held a reference during the query.
        if conn && @monitoring_connection.get != conn
          safe_close_connection(conn)
          @verified_writer = false
          @writer_info = nil
          return
        end

        if hosts.nil?
          # Unable to fetch topology. Enter panic mode.
          if conn
            @monitoring_connection.compare_and_set(conn, nil)
            safe_close_connection(conn)
          end
          @verified_writer = false
          @writer_info = nil
          return
        end

        @high_refresh_end_time = 0 if @high_refresh_end_time.positive? && monotonic_time > @high_refresh_end_time

        delay(use_high_rate: @high_refresh_end_time&.positive?)
      end

      # --- Panic mode ---

      def run_panic_mode_iteration
        if instance_monitors_empty?
          start_instance_monitors
        else
          check_new_hosts_for_instance_monitors unless writer_picked_up_from_instance_monitors?
          check_stable_instance_monitor_topologies
        end

        delay(use_high_rate: true)
      end

      def start_instance_monitors
        @writer_handoff_lock.synchronize { @instance_monitors_writer_info = nil }
        @latest_topology = nil
        cleanup_host_writer_connection

        hosts = stored_hosts || open_any_connection_and_update_topology
        # Close any previously running instance monitors.
        close_instance_monitors
        reset_instance_monitors_stop_flag

        return if hosts.nil? || @verified_writer

        hosts.first(@max_instance_monitors).each do |host_info|
          spawn_instance_monitor(host_info)
        end
      end

      # Returns true if writer was picked up from instance monitors (caller should skip further checks).
      def writer_picked_up_from_instance_monitors?
        # claim_writer? publishes the host after the connection, so read both together.
        writer_conn, writer_host = @writer_handoff_lock.synchronize do
          [@instance_monitors_writer_conn.get, @instance_monitors_writer_info]
        end
        return false unless writer_conn && writer_host

        logger.info("[#{@cluster_id}] Writer found: #{writer_host.host}")
        @monitoring_conn_lock.synchronize { @monitoring_connection.set(writer_conn, close_old: true) }
        # Avoid double-close: clear host reference without closing since we transferred ownership.
        @instance_monitors_writer_conn.set(nil, close_old: false)
        @writer_info = writer_host
        @verified_writer = true
        @high_refresh_end_time = monotonic_time + HIGH_REFRESH_DURATION_SEC

        # Wake force_refresh waiters now that the writer is verified; close_instance_monitors can take up to
        # INSTANCE_MONITOR_JOIN_TIMEOUT_SEC.
        @topology_mutex.synchronize { @topology_cv.broadcast }
        close_instance_monitors
        true
      end

      def check_new_hosts_for_instance_monitors
        hosts = @latest_topology
        return if hosts.nil? || instance_monitors_stopped?

        hosts.first(@max_instance_monitors).each do |host_info|
          existing = @instance_monitors[host_info.host]
          next if existing&.alive?

          @instance_monitors.delete(host_info.host) if existing
          next if @instance_monitors.size >= @max_instance_monitors

          spawn_instance_monitor(host_info)
        end
      end

      # Checks the stop flag and registers the thread under the lock close_instance_monitors uses to set the flag
      # and snapshot the registry, so a thread is either joined by it or never started.
      def spawn_instance_monitor(host_info)
        @instance_monitors_lock.synchronize do
          stop = @instance_monitors_stop
          return if stop.true?

          thread = Thread.new { instance_monitor(host_info, stop) }
          thread.name = "instance-monitor-#{host_info.host}"
          @instance_monitors[host_info.host] = thread
        end
      rescue ThreadError => e
        logger.warn("[#{@cluster_id}] Could not start instance monitor for #{host_info.host}: #{e.message}")
      end

      def instance_monitors_stopped?
        @instance_monitors_lock.synchronize { @instance_monitors_stop.true? }
      end

      def instance_monitors_empty?
        @instance_monitors_lock.synchronize { @instance_monitors.empty? }
      end

      # Each generation of instance monitors has its own stop flag, so a stopped thread is never revived.
      def reset_instance_monitors_stop_flag
        @instance_monitors_lock.synchronize { @instance_monitors_stop = Concurrent::AtomicBoolean.new(false) }
      end

      # --- Stable reader topologies consensus ---

      def check_stable_instance_monitor_topologies
        hosts = stored_hosts
        if hosts.nil? || hosts.empty?
          reset_stable_state
          return
        end

        monitored_ids = hosts.first(@max_instance_monitors).map(&:id)

        # update_hosts_availability takes @panic_mutex itself, so it runs after this block.
        reference_topology = @panic_mutex.synchronize do
          stable_reference_topology_locked(monitored_ids, monotonic_time)
        end
        return unless reference_topology

        update_hosts_availability(reference_topology)
        update_topology_cache(reference_topology)
        logger.debug("[#{@cluster_id}] Stable instance monitor topologies accepted")
      end

      # Requires @panic_mutex.
      # @return [Array<Host::HostInfo>, nil] the topology all monitors agree on once it has been stable for
      #   STABLE_TOPOLOGIES_DURATION_SEC; nil otherwise, resetting the timer if they disagree.
      def stable_reference_topology_locked(monitored_ids, now)
        topologies = @instance_monitor_topologies
        agreed = monitored_ids.all? { |id| @completed_one_cycle[id] } && !topologies.empty? &&
                 topologies_match?(topologies.values)
        unless agreed
          @stable_start_time = 0
          return nil
        end

        @stable_start_time = now if @stable_start_time.zero?
        return nil unless now > @stable_start_time + STABLE_TOPOLOGIES_DURATION_SEC

        @stable_start_time = 0
        topologies.values.first
      end

      def topologies_match?(topology_list)
        reference = topology_list.first
        topology_list.all? do |topo|
          topo.size == reference.size && topo.zip(reference).all? do |a, b|
            a.host == b.host && a.port == b.port && a.role == b.role && a.availability == b.availability
          end
        end
      end

      def reset_stable_state
        @panic_mutex.synchronize { @stable_start_time = 0 }
      end

      # --- Instance Monitor ---

      def instance_monitor(host_info, stop)
        conn = nil
        connection_attempts = 0
        writer_changed = false

        until stop.true?
          if conn.nil?
            conn = attempt_host_connection(host_info, connection_attempts, stop)
            if conn.nil?
              connection_attempts += 1
              record_cycle_complete(host_info, stop)
              next
            end
            connection_attempts = 0
            @instance_monitor_connections[host_info.host] = conn
          end

          # If the connection was closed externally abandon it and reconnect on the next iteration.
          if @service_container.dialect_service.driver_dialect.closed?(conn)
            @instance_monitor_connections.delete_pair(host_info.host, conn)
            conn = nil
            next
          end

          role = check_host_role(conn)
          if role.nil?
            @instance_monitor_connections.delete_pair(host_info.host, conn)
            safe_close_connection(conn)
            conn = nil
            next
          end

          if role == Host::HostRole::WRITER
            conn = nil if claim_writer?(host_info, conn, stop)
            return
          end

          # Reader path — writer_changed is sticky: once true, all subsequent fetches update the cache immediately.
          writer_changed = reader_fetch_topology(conn, host_info, writer_changed, stop)
          record_cycle_complete(host_info, stop, keep_topology: true)
          sleep(INSTANCE_MONITOR_SLEEP_SEC)
        end
      rescue StandardError => e
        logger.debug("[#{@cluster_id}] Instance Monitor #{host_info.host}: #{e.message}")
      ensure
        @instance_monitor_connections.delete_pair(host_info.host, conn) if conn
        record_cycle_complete(host_info, stop)
        # A thread killed after claim_writer? published conn still holds it, but conn then belongs to the controller
        # (as the published writer or the monitoring connection), so it must not be closed here. The two checks are not
        # atomic with a handoff; a second close is harmless because every dialect's close_connection is idempotent.
        safe_close_connection(conn) if conn && !conn.equal?(@instance_monitors_writer_conn.get) &&
                                       !conn.equal?(@monitoring_connection.get)
      end

      def attempt_host_connection(host_info, attempts, stop)
        internal_connect(host_info)
      rescue StandardError => e
        logger.debug("[#{@cluster_id}] Connection to #{host_info.host} failed: #{e.message}")
        sleep_unless_stopped(calculate_backoff(attempts), stop)
        nil
      end

      # Sleeps in INSTANCE_MONITOR_SLEEP_SEC slices so a stop is seen without waiting out a long backoff.
      def sleep_unless_stopped(duration, stop)
        deadline = monotonic_time + duration
        until stop.true?
          remaining = deadline - monotonic_time
          break if remaining <= 0

          sleep([remaining, INSTANCE_MONITOR_SLEEP_SEC].min)
        end
      end

      def check_host_role(conn)
        dialect_service = @service_container.dialect_service
        dialect_service.with_monitoring_query_timeout(conn, @monitoring_wrapper_props) { dialect_service.db_dialect.host_role(conn) }
      rescue StandardError => e
        logger.debug("[#{@cluster_id}] host_role check failed: #{e.message}")
        nil
      end

      # Finishes using conn before publishing it: once it is in @instance_monitors_writer_conn the controller may
      # close it, so this thread never touches it after the compare_and_set.
      def claim_writer?(host_info, conn, stop)
        return false if stop.true? || @instance_monitors_writer_conn.get

        hosts = query_topology_or_nil(conn)
        # A stopped generation must not hand a stale writer to the next one. If another monitor already claimed
        # the writer, the caller keeps conn and closes it in its ensure block.
        return false if stop.true? || !@instance_monitors_writer_conn.compare_and_set(nil, conn)

        @instance_monitor_connections.delete_pair(host_info.host, conn)
        update_topology_cache(hosts) if hosts && !hosts.empty?
        host_info.availability = Host::HostAvailability::AVAILABLE
        @writer_handoff_lock.synchronize { @instance_monitors_writer_info = host_info }
        stop.make_true
        logger.info("[#{@cluster_id}] Writer verified: #{host_info.host}")
        true
      end

      # Records a finished cycle unless this generation is stopped. close_instance_monitors sets the flag before
      # clearing the maps, so a stopped thread never leaves a stale entry for the next generation.
      def record_cycle_complete(host_info, stop, keep_topology: false)
        @panic_mutex.synchronize do
          next if stop.true?

          @completed_one_cycle[host_info.id] = true
          @instance_monitor_topologies.delete(host_info.id) unless keep_topology
        end
      end

      def reader_fetch_topology(conn, host_info, writer_changed, stop)
        hosts = query_topology_or_nil(conn)
        return writer_changed if hosts.nil?

        @panic_mutex.synchronize do
          unless stop.true?
            @latest_topology = hosts
            @instance_monitor_topologies[host_info.id] = hosts
          end
        end

        if writer_changed
          update_hosts_availability(hosts)
          update_topology_cache(hosts)
          return true
        end

        latest_writer = hosts.find { |h| h.role == Host::HostRole::WRITER }
        if latest_writer && @writer_info &&
           latest_writer.host != @writer_info&.host
          logger.info("[#{@cluster_id}] Writer changed: #{@writer_info&.host} -> #{latest_writer.host}")
          update_hosts_availability(hosts)
          update_topology_cache(hosts)
          return true
        end

        writer_changed
      end

      # --- Topology operations ---

      def open_any_connection_and_update_topology
        @monitoring_conn_lock.synchronize do
          existing_conn = @monitoring_connection.get
          return fetch_topology_and_update_cache(existing_conn) if existing_conn
        end

        conn = internal_connect(initial_host_info)
        return nil if conn.nil?

        @monitoring_conn_lock.synchronize do
          unless @monitoring_connection.compare_and_set(nil, conn)
            safe_close_connection(conn)
            return fetch_topology_and_update_cache(@monitoring_connection.get)
          end

          hosts = fetch_topology_and_update_cache(conn)
          if hosts.nil?
            @monitoring_connection.set(nil)
            @verified_writer = false
            @writer_info = nil
            return nil
          end

          # When the connected endpoint is the writer, record the writer as the actual instance from the
          # fetched topology rather than initial_host_info, which is typically the cluster endpoint. The
          # writer-verification check compares against instance-level topology entries, so recording the
          # cluster endpoint (which never appears in the topology) would block verification until timeout.
          if check_host_role(conn) == Host::HostRole::WRITER
            writer = hosts.find { |h| h.role == Host::HostRole::WRITER }
            if writer
              @verified_writer = true
              @writer_info = writer
            end
          end

          hosts
        end
      rescue StandardError => e
        logger.debug("[#{@cluster_id}] Failed to open monitoring connection: #{e.message}")
        nil
      end

      def fetch_topology_and_update_cache(conn)
        return nil if conn.nil?

        driver_dialect = @service_container.dialect_service.driver_dialect
        if driver_dialect.closed?(conn)
          logger.debug("[#{@cluster_id}] Monitoring connection is closed; skipping topology fetch")
          return nil
        end

        hosts = query_topology(conn)
        update_topology_cache(hosts) if hosts && !hosts.empty?
        hosts
      rescue StandardError => e
        logger.debug("[#{@cluster_id}] Topology fetch failed: #{e.message}")
        nil
      end

      # Instance monitors must outlive a failed query: the host being monitored is often the instance that is
      # restarting (e.g. the promoted writer), and an error escaping the monitor loop would end its thread for good,
      # since a monitor that is still registered is never respawned. On error the next iteration's role check fails
      # too and reconnects.
      def query_topology_or_nil(conn)
        query_topology(conn)
      rescue StandardError => e
        logger.debug("[#{@cluster_id}] Instance monitor topology query failed: #{e.message}")
        nil
      end

      def query_topology(conn)
        @service_container.dialect_service.with_monitoring_query_timeout(conn, @monitoring_wrapper_props) do
          @topology_utils.query_topology(conn, @initial_host_info, @instance_template)
        end
      end

      def stored_hosts
        # Explicitly unregistered: a monitor reading its own data must not keep itself alive.
        storage_service.get(TOPOLOGY_CACHE_NAME, @cluster_id, register_access: false)
      end

      def update_topology_cache(hosts)
        @topology_mutex.synchronize do
          storage_service.set(TOPOLOGY_CACHE_NAME, @cluster_id, hosts)
          @update_requested = false
          @topology_cv.broadcast
        end
      end

      def clear_topology_cache
        @topology_mutex.synchronize do
          storage_service.remove(TOPOLOGY_CACHE_NAME, @cluster_id)
          @update_requested = false
          @topology_cv.broadcast
        end
      end

      def update_hosts_availability(hosts)
        return if hosts.nil? || hosts.empty?

        reporting_ids = @panic_mutex.synchronize { @instance_monitor_topologies.keys }
        hosts.each do |host|
          available = reporting_ids.include?(host.id)
          host.availability = available ? Host::HostAvailability::AVAILABLE : Host::HostAvailability::UNAVAILABLE
        end
      end

      # --- force_refresh support ---

      def wait_for_topology_update(timeout_sec, verify_writer = false)
        current_hosts = stored_hosts

        @topology_mutex.synchronize do
          @update_requested = true
          @topology_cv.broadcast
        end

        return current_hosts if timeout_sec.zero?

        deadline = monotonic_time + timeout_sec
        @topology_mutex.synchronize do
          # We are checking reference equality instead of value equality. We will break out of the loop if there is a
          # new entry in the topology cache, even if current_hosts contains the same hosts as stored_hosts.
          #
          # When verify_writer is set, a fresh cache entry is not enough: right after failover the topology query can
          # still report the demoted writer as the writer (e.g. Aurora MySQL's replica_host_status is eventually
          # consistent), so we keep waiting until the cached writer matches the writer this monitor has independently
          # verified by probing instances directly, or the timeout is hit.
          while wait_for_topology?(current_hosts, verify_writer) && monotonic_time < deadline && !stopped?
            remaining = deadline - monotonic_time
            break if remaining <= 0

            @topology_cv.wait(@topology_mutex, remaining)
          end
        end

        latest = stored_hosts
        if latest.equal?(current_hosts)
          raise Timeout::Error, "Topology not updated within #{timeout_sec}s for cluster #{@cluster_id}"
        elsif verify_writer && !cached_writer_verified?(latest)
          raise Timeout::Error, "Topology writer did not match the verified writer within #{timeout_sec}s for cluster #{@cluster_id}"
        end

        latest
      end

      # Returns true while force_refresh should keep waiting for a topology update.
      def wait_for_topology?(current_hosts, verify_writer)
        return true if stored_hosts.equal?(current_hosts)

        # A new cache entry arrived. When verifying the writer, keep waiting until the topology writer matches the
        # writer the monitor has verified directly.
        verify_writer && !cached_writer_verified?(stored_hosts)
      end

      # Returns true when the writer in the given topology matches the writer this monitor has verified by probing
      # instances directly. Returns false when either is missing so the caller keeps waiting.
      def cached_writer_verified?(hosts)
        return false unless @verified_writer

        verified_writer = @writer_info
        return false if verified_writer.nil? || hosts.nil?

        cached_writer = hosts.find { |h| h.role == Host::HostRole::WRITER }
        return false if cached_writer.nil?

        # During a Blue/Green switchover the freshly cached topology is read from a green node, so its
        # writer carries a green-prefixed identifier (e.g. "instance-green-abc123") while the writer this
        # monitor verified by probing is the blue identifier. Strip the green marker from both sides so
        # the same logical instance matches across the rename.
        return true if green_normalized(cached_writer.host) == green_normalized(verified_writer.host)

        cached_writer.id && verified_writer.id &&
          green_normalized(cached_writer.id) == green_normalized(verified_writer.id)
      end

      # Strips a Blue/Green "-green-xxxxxx" marker from a host or instance id so blue and green
      # identifiers for the same instance compare equal. Non-green values are returned unchanged.
      def green_normalized(value)
        return value if value.nil?

        Utils::RdsUtils.remove_green_instance_prefix(value)
      end

      # --- Reset ---

      def reset!
        logger.debug("[#{@cluster_id}] Monitor reset")
        close_instance_monitors
        reset_instance_monitors_stop_flag
        @monitoring_conn_lock.synchronize { @monitoring_connection.set(nil) }
        @verified_writer = false
        @writer_info = nil
        @high_refresh_end_time = 0
        clear_topology_cache

        @topology_mutex.synchronize do
          @update_requested = true
          @topology_cv.broadcast
        end
      end

      # --- Cleanup helpers ---

      # Stops the current generation of instance monitors and joins their threads. Each thread closes its own
      # connection when it sees the stop flag or its in-flight query times out; the controller never closes it.
      # Threads still running after INSTANCE_MONITOR_JOIN_TIMEOUT_SEC are killed, and their ensure blocks close
      # their connections.
      def close_instance_monitors
        threads = []
        @instance_monitors_lock.synchronize do
          @instance_monitors_stop.make_true
          threads = @instance_monitors.values
          @instance_monitors.clear
        end

        deadline = monotonic_time + INSTANCE_MONITOR_JOIN_TIMEOUT_SEC
        stragglers = threads.reject { |t| t.join([deadline - monotonic_time, 0].max) }
        kill_stragglers(stragglers)

        # Safe even with survivors: claim_writer? never uses the writer connection after publishing it.
        cleanup_host_writer_connection

        # The stop flag is already set, so no thread writes into these maps after the clear.
        @panic_mutex.synchronize do
          @stable_start_time = 0
          @instance_monitor_topologies.clear
          @completed_one_cycle.clear
        end
      end

      # @return [Array<Thread>] threads still running after being killed and given STRAGGLER_KILL_JOIN_TIMEOUT_SEC
      def kill_stragglers(stragglers)
        return [] if stragglers.empty?

        logger.debug("[#{@cluster_id}] #{stragglers.size} instance monitor thread(s) still running after " \
                     "#{INSTANCE_MONITOR_JOIN_TIMEOUT_SEC}s; killing them so their ensure blocks can close " \
                     'their connections in the owning thread')
        stragglers.each(&:kill)
        kill_deadline = monotonic_time + STRAGGLER_KILL_JOIN_TIMEOUT_SEC
        survivors = stragglers.reject { |t| t.join([kill_deadline - monotonic_time, 0].max) }
        unless survivors.empty?
          logger.warn("[#{@cluster_id}] #{survivors.size} instance monitor thread(s) did not exit after being killed; " \
                      'each closes its own connection when it finishes')
        end
        survivors
      end

      def cleanup_host_writer_connection
        # Avoid double-close if the monitoring connection already owns this reference.
        @monitoring_conn_lock.synchronize do
          if @monitoring_connection.get.equal?(@instance_monitors_writer_conn.get)
            @instance_monitors_writer_conn.set(nil, close_old: false)
          else
            @instance_monitors_writer_conn.set(nil)
          end
        end
      end

      # --- Delay ---

      def delay(use_high_rate:)
        use_high_rate = true if @high_refresh_end_time.positive? && monotonic_time < @high_refresh_end_time

        @topology_mutex.synchronize do
          if @update_requested
            use_high_rate = true
            @update_requested = false
          end
          duration = use_high_rate ? @high_refresh_rate_sec : @refresh_rate_sec
          @topology_cv.wait(@topology_mutex, duration) unless stopped?
        end
      end

      # --- Utilities ---

      def monotonic_time
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def safe_close_connection(conn)
        @service_container.dialect_service.driver_dialect.close_connection(conn) if conn
      rescue StandardError
        nil
      end

      def calculate_backoff(attempt)
        backoff = INITIAL_BACKOFF_SEC * (2**[attempt, 6].min)
        backoff = [backoff, MAX_BACKOFF_SEC].min
        backoff * (0.5 + (rand * 0.5))
      end

      def event_publisher
        @service_container.event_publisher
      end

      def storage_service
        @service_container.storage_service
      end

      def initial_host_info
        @service_container.connection_service.initial_host_info
      end

      def internal_connect(host_info)
        @service_container.plugin_manager.internal_connect(host_info, @monitoring_driver_props.dup, @monitoring_wrapper_props, false)
      end
    end
  end
end
