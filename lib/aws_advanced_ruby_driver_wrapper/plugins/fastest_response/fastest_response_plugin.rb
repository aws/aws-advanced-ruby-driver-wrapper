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
require_relative '../../host/fastest_response_selector'
require_relative '../../logging'
require_relative '../../property_definition'
require_relative '../../ruby_method'
require_relative 'response_time_monitor'

module AwsAdvancedRubyDriverWrapper
  module Plugins
    module FastestResponse
      # Starts the background measurements that the fastest_response host selection strategy ranks hosts by (see
      # Host::FastestResponseSelector, which requires this plugin).
      class FastestResponsePlugin
        include Logging

        PLUGIN_CODE = 'fastest_response'
        SUBSCRIBED_METHODS = Set['connect', RubyMethod::CONNECTION_CLOSE.name].freeze
        # The least time a monitor stays registered unused; the expiry is max(this, 2 * the interval).
        MIN_MONITOR_EXPIRATION_SEC = 600
        TOKENS = Concurrent::AtomicFixnum.new
        private_constant :TOKENS

        attr_reader :subscribed_methods

        def initialize(service_container, props = ::Concurrent::Map.new)
          @service_container = service_container
          @subscribed_methods = SUBSCRIBED_METHODS
          @cluster_id = PropertyDefinition::CLUSTER_ID.get_string(service_container.connection_service.wrapper_props)
          @token = TOKENS.increment # identifies this connection to the selector
          @finalizer_defined = false
          @settings = build_settings(props)
          # Only the first registration of the type takes effect.
          service_container.monitor_service.register_type(
            ResponseTimeMonitor::MONITOR_TYPE,
            expiration_timeout_sec: [MIN_MONITOR_EXPIRATION_SEC, 2 * @settings.interval_sec].max
          )
        end

        # Starts the monitor on every connection, not only the initial one, so a monitor that exited or failed to start
        # is restarted by the next connect. Host selection never starts it: until a connect does, nothing is measured and
        # the strategy chooses at random.
        def connect(_host_info, _driver_props, _is_initial_connection, pipeline_callable)
          connection = pipeline_callable.call
          register_connection
          start_monitor
          connection
        end

        # Only connection.close is subscribed to, to know the connection no longer needs measurements.
        def execute(method_name, pipeline_callable, *_args, **_kwargs, &)
          pipeline_callable.call
        ensure
          unregister_connection if method_name.to_s == RubyMethod::CONNECTION_CLOSE.name
        end

        # Builds the finalizer for a plugin collected without its connection closed. It must not refer to the plugin.
        # @api private
        def self.release_when_collected(cluster_id, token)
          ->(_object_id) { Host::FastestResponseSelector.connection_closed(cluster_id, token) }
        end

        private

        # An open connection keeps the monitor running until it is closed or garbage collected. A connection that is
        # leaked, for example by a pool that is never closed, therefore keeps the monitor running indefinitely, at the cost
        # of one thread and at most one monitoring connection per host.
        def register_connection
          Host::FastestResponseSelector.connection_opened(@cluster_id, @token)
          return if @finalizer_defined

          ObjectSpace.define_finalizer(self, self.class.release_when_collected(@cluster_id, @token))
          @finalizer_defined = true
        end

        def unregister_connection
          Host::FastestResponseSelector.connection_closed(@cluster_id, @token)
        end

        # Never raises, so a monitor problem cannot fail a connection or selection; the next one retries.
        def start_monitor
          Host::FastestResponseSelector.touch
          ResponseTimeMonitor.ensure_monitor(@service_container, @cluster_id, @settings)
        rescue StandardError => e
          logger.warn { "Failed to start the response time monitor: #{e.message}" }
        end

        def build_settings(props)
          connection_service = @service_container.connection_service
          prefix = PropertyDefinition::FRT_MONITORING_PREFIX
          prefixed_wrapper = connection_service.prefixed_wrapper_config[prefix] || ::Concurrent::Map.new
          prefixed_driver = connection_service.prefixed_driver_config[prefix] || ::Concurrent::Map.new

          wrapper_props = connection_service.wrapper_props.dup
          prefixed_wrapper.each { |key, value| wrapper_props[key] = value }
          driver_props = connection_service.driver_props.dup
          prefixed_driver.each { |key, value| driver_props[key] = value }

          timeout_sec = PropertyDefinition::FASTEST_RESPONSE_MEASUREMENT_TIMEOUT_SEC.get_float(props)
          timeout_sec = apply_timeout(wrapper_props, driver_props, prefixed_wrapper, prefixed_driver, timeout_sec)
          @service_container.dialect_service.driver_dialect.apply_monitoring_defaults(driver_props)

          ResponseTimeMonitor::Settings.new(
            interval_sec: PropertyDefinition::FASTEST_RESPONSE_MEASUREMENT_INTERVAL_SEC.get_float(props),
            timeout_sec:,
            driver_props:,
            wrapper_props:
          )
        end

        # Sets the driver's query timeout (see DriverDialect#query_timeout_property) to +timeout_sec+, keeping a shorter
        # one inherited from the connection. An explicit frt_monitoring_ override wins. 0 sets none. A driver timeout in
        # driver_props takes whole seconds (mysql2 truncates a fraction, so 0.5 would become 0, which means none), so it
        # is rounded up.
        # @return [Numeric] the timeout a measurement round trip is bounded by, for sizing the measurement deadline
        def apply_timeout(wrapper_props, driver_props, prefixed_wrapper, prefixed_driver, timeout_sec)
          return timeout_sec unless timeout_sec.positive?

          target, key = @service_container.dialect_service.driver_dialect.query_timeout_property
          if target.nil?
            logger.debug { 'No measurement timeout applied: the driver dialect has no query timeout property' }
            return timeout_sec
          end

          props, prefixed = target == :wrapper_props ? [wrapper_props, prefixed_wrapper] : [driver_props, prefixed_driver]
          timeout_sec = timeout_sec.ceil if target == :driver_props
          unless prefixed.key?(key)
            applied = tighter_timeout(props[key], timeout_sec)
            # An inherited fraction is truncated by the driver too (0.5 becomes 0, meaning none), so it is rounded up as well.
            props[key] = target == :driver_props ? applied.to_f.ceil : applied
          end
          timeout_sec
        end

        # @param inherited [Numeric, String, nil] the timeout the connection's own props set, if any
        # @return [Numeric] the inherited timeout if positive and shorter than +timeout_sec+, else +timeout_sec+
        def tighter_timeout(inherited, timeout_sec)
          inherited_sec = inherited.to_f
          inherited_sec.positive? && inherited_sec < timeout_sec ? inherited : timeout_sec
        end
      end
    end
  end
end
