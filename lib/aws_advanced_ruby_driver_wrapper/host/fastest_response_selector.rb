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
require_relative '../errors'
require_relative '../property_definition'
require_relative 'host_availability'

module AwsAdvancedRubyDriverWrapper
  module Host
    # Selects the available host with the lowest response time, as measured in the background by the fastest_response
    # plugin (see Plugins::FastestResponse::ResponseTimeMonitor). Naming this strategy without 'fastest_response' in
    # wrapper_plugins raises an AwsError when the connection is set up.
    #
    # A host without a fresh measurement ranks after measured hosts. Ties, and the choice while nothing is measured
    # yet, are broken at random.
    #
    # Measurements are shared process-wide, keyed by host name. Connections to a cluster share one monitor, so the
    # first to start it decides the interval, timeouts, credentials and frt_monitoring_ overrides for all of them.
    class FastestResponseSelector
      STRATEGY_NAME = 'fastest_response'
      PLUGIN_CODE = 'fastest_response'
      # The least time between attempts to start a cluster's monitor from selections that find nothing measured.
      MONITOR_START_RETRY_SEC = 1.0

      # A response time in milliseconds, the monotonic time it expires at, and the monitor that recorded it.
      Measurement = Data.define(:response_time_ms, :expires_at, :owner)

      @measurements = Concurrent::Map.new
      @last_activity = Concurrent::AtomicReference.new(Process.clock_gettime(Process::CLOCK_MONOTONIC))
      @monitor_starters = Concurrent::Map.new
      @last_start_attempts = Concurrent::Map.new
      @open_connections = Concurrent::Map.new

      class << self
        # Stores the response time measured for a host.
        # @param host_name [String] the host's name
        # @param response_time_ms [Float] the mean round trip time in milliseconds
        # @param ttl_sec [Numeric] how long the measurement may be used
        # @param owner [Object, nil] the monitor recording it, so that only it can remove it
        def record(host_name, response_time_ms, ttl_sec:, owner: nil)
          @measurements[host_name] = Measurement.new(response_time_ms:, expires_at: now + ttl_sec, owner:)
        end

        # @return [Float, nil] the host's response time in milliseconds, or nil if it has none or it has expired
        def response_time_ms(host_name)
          measurement = @measurements[host_name]
          return nil if measurement.nil?

          if measurement.expires_at < now
            @measurements.delete_pair(host_name, measurement)
            return nil
          end

          measurement.response_time_ms
        end

        # Removes a host's measurement; with +owner+, only if that monitor recorded it, so a monitor being replaced
        # cannot remove its replacement's.
        def remove(host_name, owner: nil)
          measurement = @measurements[host_name]
          return if measurement.nil?
          return unless owner.nil? || measurement.owner.equal?(owner)

          @measurements.delete_pair(host_name, measurement)
        end

        # Removes every measurement the given monitor recorded.
        def remove_owned_by(owner)
          @measurements.each_pair { |host_name, measurement| remove(host_name, owner:) if measurement.owner.equal?(owner) }
        end

        # Records that the strategy or plugin was just used, which keeps the monitors running.
        def touch
          @last_activity.set(now)
        end

        # @return [Float] seconds since the strategy or the plugin was last used
        def idle_for_sec
          now - @last_activity.get
        end

        # Registers how to start a cluster's monitor, replacing any earlier registration, so that a selection can start
        # one that exited or failed (see #select_host).
        # @param cluster_id [String] the cluster the monitor measures
        # @param starter [#call] starts the monitor if it is not running, and must not raise
        def register_monitor_starter(cluster_id, starter)
          @monitor_starters[cluster_id] = starter
        end

        # Starts the cluster's monitor if a plugin registered a way to and it is not running. Attempts are at least
        # MONITOR_START_RETRY_SEC apart per cluster.
        # @param cluster_id [String]
        def start_monitor(cluster_id)
          starter = @monitor_starters[cluster_id]
          return if starter.nil?

          current = now
          last = @last_start_attempts[cluster_id]
          return if last && current - last < MONITOR_START_RETRY_SEC

          @last_start_attempts[cluster_id] = current
          starter.call
        end

        # Records that a connection using the plugin is open, which keeps the cluster's monitor running: a pooled
        # application may go hours without selecting a host and still needs measurements at failover.
        # @param cluster_id [String]
        # @param token [Object] identifies the connection; recording it again changes nothing
        def connection_opened(cluster_id, token)
          (@open_connections[cluster_id] ||= Concurrent::Map.new)[token] = true
        end

        # Records that a connection is closed, or has been garbage collected.
        def connection_closed(cluster_id, token)
          @open_connections[cluster_id]&.delete(token)
        end

        # @return [Boolean] whether a connection that uses the plugin is open for the cluster
        def connections_open?(cluster_id)
          tokens = @open_connections[cluster_id]
          !tokens.nil? && !tokens.empty?
        end

        # Forgets what a forked child inherited: measurements from monitors whose threads did not survive, and open
        # connections (the child's own register again). Starters are kept, so the child's first selection starts a monitor.
        def release_after_fork
          @measurements.clear
          @last_start_attempts.clear
          @open_connections.clear
          touch
        end

        # Forgets everything recorded and restarts the idle clock.
        def clear_cache
          @measurements.clear
          @monitor_starters.clear
          @last_start_attempts.clear
          @open_connections.clear
          touch
        end

        private

        def now
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end
      end

      # Raises unless wrapper_plugins includes the fastest_response plugin, which measures the response times. Called
      # by HostService.validate_strategy! when a plugin that names this strategy is created.
      #
      # @param props [Hash, Concurrent::Map] the connection's wrapper properties
      # @raise [Errors::AwsError] if the plugin is not enabled
      def validate_props!(props)
        plugins = PropertyDefinition::PLUGINS.get(props).to_s.split(',').map(&:strip)
        return if plugins.include?(PLUGIN_CODE)

        raise Errors::AwsError,
              "The '#{STRATEGY_NAME}' host selection strategy requires the '#{PLUGIN_CODE}' plugin, which measures the " \
              "response time of each host. Add '#{PLUGIN_CODE}' to wrapper_plugins (currently: #{plugins.join(',')})."
      end

      # Selects the available host with the lowest response time matching the requested role.
      #
      # @param hosts [Array<HostInfo>] list of hosts to pick from.
      # @param role [Symbol, nil] the desired host role, or nil for no preference.
      # @param props [Hash, Concurrent::Map, nil] the connection's wrapper properties; when given, they must enable
      #   the fastest_response plugin.
      # @return [HostInfo, nil] the selected host, or nil if no hosts are eligible.
      # @raise [Errors::AwsError] if +props+ do not enable the fastest_response plugin
      def select_host(hosts, role, props = nil)
        validate_props!(props) unless props.nil?
        self.class.touch

        eligible = []
        fastest = []
        fastest_ms = nil
        hosts.each do |host|
          next unless (role.nil? || host.role == role) && host.availability == HostAvailability::AVAILABLE

          eligible << host
          response_time = self.class.response_time_ms(host.host)
          next if response_time.nil? || (fastest_ms && response_time > fastest_ms)

          if fastest_ms.nil? || response_time < fastest_ms
            fastest = []
            fastest_ms = response_time
          end
          fastest << host
        end

        # Nothing measured also means the monitor exited or never started. Restart it after the touch above, so it does
        # not see the idle period that ended it.
        self.class.start_monitor(PropertyDefinition::CLUSTER_ID.get_string(props)) if fastest.empty? && !eligible.empty? && !props.nil?

        fastest.empty? ? eligible.sample : fastest.sample
      end
    end
  end
end
