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

require 'concurrent'
require_relative '../../driver_dialects/driver_dialect'
require_relative '../../host/fastest_response_selector'
require_relative '../../logging'
require_relative '../../monitoring/monitor'
require_relative '../../monitoring/monitor_connection'
require_relative '../../monitoring/monitor_state'
require_relative '../../utils/events/host_list_changed_event'
require_relative '../../utils/events/monitor_reset_event'

module AwsAdvancedRubyDriverWrapper
  module Plugins
    module FastestResponse
      # Measures the response time of every host of a cluster in the background and publishes it for
      # Host::FastestResponseSelector. One monitor runs per cluster, shared by every connection in the process.
      #
      # Each cycle it reads the host list, releases what it holds for hosts that left, and starts a measurement of every
      # host that is not still being measured, on the shared IO pool. Measurements publish their own results and are not
      # joined, so a slow host never delays the others. A HostListChangedEvent for the cluster starts a cycle early, which
      # measures only the hosts not measured before: the event also fires whenever a new connection reads its first host
      # list, so measuring every host each time would make the probe rate follow the connection rate. Every host is
      # measured once per interval regardless. A MonitorResetEvent (published after a blue/green switchover) makes the
      # monitor drop its connection to each host the event names and measure the host again, because the connection may
      # now lead to a different server.
      #
      # A measurement is the mean of NUM_OF_MEASURES round trips in milliseconds, on a monitoring connection kept from
      # cycle to cycle until a probe fails; a failed probe removes the measurement. One that overruns its deadline is
      # abandoned.
      #
      # The monitor exits after IDLE_EXIT_SEC (at least twice the interval) without use of the strategy or plugin and
      # without an open plugin connection. The next connection that uses the plugin starts it again.
      class ResponseTimeMonitor < Monitoring::Monitor
        include Logging

        MONITOR_TYPE = :response_time
        NUM_OF_MEASURES = 5
        IDLE_EXIT_SEC = 600
        TERMINATION_TIMEOUT_SEC = 5.0
        DEADLINE_MARGIN_SEC = 2.0
        # A measurement running longer than this, at least, stops its host being ranked on its previous result.
        MIN_STALE_AFTER_SEC = 10.0
        PROBE_SQL = 'SELECT 1'
        DEAD_STATES = [Monitoring::MonitorState::STOPPED, Monitoring::MonitorState::ERROR].freeze
        SUBSCRIBED_EVENTS = Set[Utils::Events::HostListChangedEvent, Utils::Events::MonitorResetEvent].freeze

        # Serialises replacing a stopped monitor, so that two threads cannot each replace the other's.
        RESTART_LOCK = Mutex.new
        private_constant :RESTART_LOCK

        # The measurement settings shared by every monitor the plugin starts.
        # @!attribute interval_sec [Float] seconds between measurements
        # @!attribute timeout_sec [Float] seconds one measurement may take, 0 for the driver dialect's default
        # @!attribute driver_props [Concurrent::Map] driver props of the monitoring connections
        # @!attribute wrapper_props [Concurrent::Map] wrapper props of the monitoring connections
        Settings = Data.define(:interval_sec, :timeout_sec, :driver_props, :wrapper_props)

        # A running measurement, and whether it was abandoned for overrunning its deadline.
        Pending = Struct.new(:future, :started_at, :abandoned)
        private_constant :Pending

        # Returns the cluster's running monitor, starting one if there is none. A stopped or failed monitor is replaced.
        # @param service_container [Services::ServiceContainer] the container of the connection that needs the monitor
        # @param cluster_id [String] the cluster the monitor measures
        # @param settings [Settings] the measurement settings
        # @return [ResponseTimeMonitor]
        def self.ensure_monitor(service_container, cluster_id, settings)
          monitor_service = service_container.monitor_service
          build = ->(container) { new(container, cluster_id, settings) }
          monitor = monitor_service.run_if_absent(MONITOR_TYPE, cluster_id, service_container, &build)
          return monitor unless dead?(monitor)

          RESTART_LOCK.synchronize do
            current = monitor_service.get(MONITOR_TYPE, cluster_id)
            monitor_service.remove(MONITOR_TYPE, cluster_id) if dead?(current)
            monitor_service.run_if_absent(MONITOR_TYPE, cluster_id, service_container, &build)
          end
        end

        def self.dead?(monitor)
          DEAD_STATES.include?(monitor&.state)
        end
        private_class_method :dead?

        def initialize(service_container, cluster_id, settings)
          super(termination_timeout_sec: TERMINATION_TIMEOUT_SEC)
          @service_container = service_container
          @cluster_id = cluster_id
          @settings = settings
          @connections = Concurrent::Map.new
          @members = Concurrent::Map.new
          @closed = Concurrent::AtomicBoolean.new(false)
          @pending = Concurrent::Map.new
          @gauges = {}
          @wake_lock = Mutex.new
          @wake = ConditionVariable.new
          @wake_requested = false
          @reset_hosts = Concurrent::Set.new
          @started = Concurrent::Map.new
          @next_full_cycle_at = nil
        end

        def stop
          @closed.make_true
          @stop_flag.make_true
          wake
          super
        end

        # Starts the next cycle now when the cluster's host list changed or its monitors were reset. Does no more than
        # note which hosts to reset, since events are delivered on the publisher's thread.
        # @param event [Utils::Events::HostListChangedEvent, Utils::Events::MonitorResetEvent]
        def process_event(event)
          return unless event.cluster_id == @cluster_id

          event.endpoints.each { |endpoint| @reset_hosts << endpoint.to_s.downcase } if event.is_a?(Utils::Events::MonitorResetEvent)
          wake
        end

        def close
          @connections.each_key { |name| close_connection(name) }
        end

        def abandon_connections
          @connections.each_value(&:abandon)
          @connections.clear
        end

        private

        def monitor
          logger.debug { "[#{@cluster_id}] Started response time monitor" }
          @closed.make_false
          @service_container.event_publisher.subscribe(self, SUBSCRIBED_EVENTS)
          until stopped?
            update_activity
            break if idle?

            keep_registered
            full = full_cycle_due?
            hosts = current_hosts
            # No host list, or an empty one (a cluster always has a writer), means the topology could not be read: skip
            # the cycle and keep what is held.
            unless hosts.nil? || hosts.empty?
              track_hosts(hosts)
              apply_resets
              measure_all(hosts, full:)
            end
            wait_for_next_cycle
          end
        ensure
          @service_container.event_publisher.unsubscribe(self, SUBSCRIBED_EVENTS)
          # Closed first, so a measurement still running publishes nothing and closes its own connection when it ends.
          @closed.make_true
          @members.clear
          Host::FastestResponseSelector.remove_owned_by(self)
          release_gauges(@gauges.keys)
          close
          logger.debug { "[#{@cluster_id}] Stopped response time monitor" }
        end

        # Starts a full cycle when the interval since the last one has passed, and schedules the next. Any other cycle
        # was started early by an event.
        def full_cycle_due?
          now = monotonic_time
          return false unless @next_full_cycle_at.nil? || now >= @next_full_cycle_at

          @next_full_cycle_at = now + @settings.interval_sec
          true
        end

        def idle_exit_sec
          [IDLE_EXIT_SEC, 2 * @settings.interval_sec].max
        end

        # Idle: the strategy and plugin are unused for a while and no plugin connection is open. An open connection keeps
        # the monitor running, since a failover can need measurements at any time.
        def idle?
          Host::FastestResponseSelector.idle_for_sec > idle_exit_sec && !Host::FastestResponseSelector.connections_open?(@cluster_id)
        end

        # Renews the registration, which the monitor service lets lapse (and then stops the monitor) when unused.
        def keep_registered
          @service_container.monitor_service.get(MONITOR_TYPE, @cluster_id)
        end

        # Reads the provider's shared topology cache, not HostService#refresh_host_list, which would replace the owning
        # connection's host list.
        # @return [Array<HostInfo>, nil] the hosts, or nil if they could not be read
        def current_hosts
          host_service = @service_container.host_service
          host_service.host_list_provider&.refresh || host_service.all_hosts
        rescue StandardError => e
          logger.debug { "[#{@cluster_id}] Failed to read the host list: #{e.message}" }
          nil
        end

        # Makes +hosts+ the members and releases what is held for hosts that left. Members are updated first, so a
        # measurement of a departed host that ends meanwhile removes itself (see #publish).
        def track_hosts(hosts)
          names = hosts.to_set(&:url)
          @members.each_key { |name| @members.delete(name) unless names.include?(name) }
          @started.each_key { |name| @started.delete(name) unless names.include?(name) }
          hosts.each { |host| @members[host.url] = host }

          @connections.each_key do |name|
            next if names.include?(name)

            close_connection(name)
            Host::FastestResponseSelector.remove(name, owner: self)
          end
          release_gauges(@gauges.keys.reject { |name| names.include?(name) })
        end

        # Drops the connection and measurement of every member a MonitorResetEvent named, so the next measurement opens a
        # new connection to whatever the host name leads to now. A host being measured is left until its measurement ends,
        # and reset in a later cycle.
        def apply_resets
          return if @reset_hosts.empty?

          requested = @reset_hosts.to_a
          members = @members.each_pair.group_by { |_url, host| host.host.downcase }
          (requested - members.keys).each { |endpoint| @reset_hosts.delete(endpoint) }
          (requested & members.keys).each do |endpoint|
            urls = members[endpoint].map(&:first)
            next if urls.any? { |url| measuring?(url) }

            @reset_hosts.delete(endpoint)
            urls.each { |url| reset_host(url) }
          end
        end

        def reset_host(url)
          @started.delete(url)
          close_connection(url)
          Host::FastestResponseSelector.remove(url, owner: self)
          logger.debug { "[#{url}] Reset the monitoring connection after a monitor reset" }
        end

        # @param full [Boolean] true to measure every host, false to measure only the hosts not measured before
        def measure_all(hosts, full: true)
          register_gauges(hosts)
          abandon_overdue
          start_measurements(hosts, full:)
        end

        # Starts a measurement of every host not still being measured, so a connection is never used by two threads. A
        # measurement running for over stale_after_sec removes its host's previous result, so the host ranks after the
        # measured ones until the measurement ends.
        def start_measurements(hosts, full: true)
          @pending.each_pair { |name, pending| @pending.delete(name) if pending.future.resolved? }
          hosts.each do |host|
            next if !full && @started.key?(host.url)

            pending = @pending[host.url]
            if pending
              Host::FastestResponseSelector.remove(host.url, owner: self) if monotonic_time - pending.started_at > stale_after_sec
              next
            end

            @started[host.url] = true
            future = Concurrent::Promises.future_on(:io, host) { |measured| measure_and_publish(measured) }
            @pending[host.url] = Pending.new(future, monotonic_time, false)
          end
        end

        def stale_after_sec
          [@settings.interval_sec, MIN_STALE_AFTER_SEC].max
        end

        # @return [Boolean] whether the host's running measurement was abandoned, so its result must not be used
        def abandoned?(host)
          @pending[host.url]&.abandoned == true
        end

        # A measurement can outlive the monitor, so it closes its own connection if the monitor has retired.
        def measure_and_publish(host)
          publish(host, measure(host))
        ensure
          @connections.delete(host.url)&.close if retired?
        end

        # Closes the host's connection unless a measurement is using it; that one closes it when it ends, or the next
        # cycle does. Closing a connection another thread is querying is unsafe.
        def close_connection(name)
          return if measuring?(name)

          @connections.delete(name)&.close
        end

        def measuring?(name)
          pending = @pending[name]
          !pending.nil? && !pending.future.resolved?
        end

        def retired?
          @closed.true? || stopped?
        end

        # A measurement still running after the deadline belongs to a hung host. A probe cannot be interrupted, so its
        # connection is abandoned and its result removed. The host is measured again once the hung call returns.
        def abandon_overdue
          now = monotonic_time
          @pending.each do |name, pending|
            next if pending.abandoned || pending.future.resolved? || now - pending.started_at <= deadline_sec

            pending.abandoned = true
            @connections.delete(name)&.abandon
            Host::FastestResponseSelector.remove(name, owner: self)
            logger.debug { "[#{name}] Response time measurement exceeded #{deadline_sec.round(1)}s; abandoned its connection" }
          end
        end

        # Publishes a result unless it failed, was abandoned, or its host left or the monitor retired. Membership is
        # checked again after recording: a release between the first check and the write found nothing to remove, so
        # the measurement removes itself. A selection can see it in between, for as long as a map write.
        def publish(host, mean_ms)
          name = host.url
          if mean_ms.nil? || abandoned?(host) || !current_member?(name)
            Host::FastestResponseSelector.remove(name, owner: self)
            return
          end

          Host::FastestResponseSelector.record(name, mean_ms, ttl_sec: measurement_ttl_sec, owner: self)
          if current_member?(name)
            logger.debug { "[#{name}] Response time #{mean_ms.round(3)} ms" }
          else
            Host::FastestResponseSelector.remove(name, owner: self)
          end
        end

        def current_member?(name)
          !retired? && @members.key?(name)
        end

        # The longest a slow but working measurement takes: the connect plus NUM_OF_MEASURES round trips, each up to the
        # timeout. A hung connect, which not every driver bounds, is cut off by it too.
        def deadline_sec
          timeout = @settings.timeout_sec.positive? ? @settings.timeout_sec : DriverDialects::DriverDialect::DEFAULT_MONITORING_TIMEOUT_SEC
          ((NUM_OF_MEASURES + 1) * timeout) + DEADLINE_MARGIN_SEC
        end

        # Long enough that a host measured every cycle is never without a measurement, even if one cycle is skipped.
        def measurement_ttl_sec
          3 * @settings.interval_sec
        end

        # @return [Float, nil] the mean of NUM_OF_MEASURES round trips in milliseconds, or nil if one failed
        def measure(host)
          connection = open_connection(host)
          return nil if connection.nil?

          durations = []
          NUM_OF_MEASURES.times do
            return nil if stopped? || abandoned?(host)

            durations << probe(connection)
          end
          durations.sum / durations.size
        rescue StandardError => e
          logger.debug { "[#{host.url}] Response time measurement failed: #{e.message}" }
          @connections.delete(host.url)&.close
          nil
        ensure
          close_abandoned(connection) if connection && abandoned?(host)
        end

        # The monitor dropped an abandoned connection while this thread was still inside a query on it, so no one else
        # holds it. Now that the call has returned, this thread is its only user and closes it.
        def close_abandoned(connection)
          @service_container.dialect_service.driver_dialect.close_connection(connection)
        rescue StandardError => e
          logger.debug { "Failed to close an abandoned monitoring connection: #{e.message}" }
        end

        # @return [Float] the duration of one round trip, in milliseconds
        def probe(connection)
          dialect_service = @service_container.dialect_service
          started = monotonic_time
          dialect_service.with_monitoring_query_timeout(connection, @settings.wrapper_props) do
            dialect_service.driver_dialect.execute(connection, PROBE_SQL)
          end
          (monotonic_time - started) * 1000.0
        end

        def open_connection(host)
          return nil if retired?

          holder = @connections.compute_if_absent(host.url) do
            Monitoring::MonitorConnection.new(@service_container.dialect_service.driver_dialect)
          end
          connection = holder.get
          return connection if !connection.nil? && !@service_container.dialect_service.driver_dialect.closed?(connection)

          logger.debug { "[#{host.url}] Opening a monitoring connection" }
          connection = @service_container.plugin_manager.internal_connect(
            host, @settings.driver_props.dup, @settings.wrapper_props, false
          )
          holder.set(connection)
          connection
        rescue StandardError => e
          logger.debug { "[#{host.url}] Failed to open a monitoring connection: #{e.message}" }
          nil
        end

        def register_gauges(hosts)
          hosts.each do |host|
            next if @gauges.key?(host.url)

            host_name = host.url
            @gauges[host_name] = @service_container.telemetry_factory.create_gauge("frt.response.time.#{host.id || host_name}") do
              Host::FastestResponseSelector.response_time_ms(host_name) || -1
            end
          end
        end

        # Stops gauges reporting. A gauge cannot be removed: one without a callback is skipped when metrics are
        # collected, and creating it again sets a new callback.
        def release_gauges(host_names)
          host_names.each do |name|
            gauge = @gauges.delete(name)
            gauge.callback = nil if gauge.respond_to?(:callback=)
          end
        end

        def wake
          @wake_lock.synchronize do
            @wake_requested = true
            @wake.broadcast
          end
        end

        # Waits until the next full cycle is due, ending early on a wake-up, including one that arrived during the cycle.
        def wait_for_next_cycle
          @wake_lock.synchronize do
            remaining = @next_full_cycle_at ? @next_full_cycle_at - monotonic_time : @settings.interval_sec
            @wake.wait(@wake_lock, remaining) unless stopped? || @wake_requested || remaining <= 0
            @wake_requested = false
          end
        end

        def monotonic_time
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end
      end
    end
  end
end
