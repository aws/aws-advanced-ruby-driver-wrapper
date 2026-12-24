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
require_relative '../logging'

module AwsAdvancedRubyDriverWrapper
  module Plugins
    # Measures how long each call takes to run through the rest of the plugin chain and adds it to a
    # process-wide total. A call run inside another call is counted once. Enabled with the +execute_time+ plugin code.
    class ExecuteTimePlugin
      include Logging

      SUBSCRIBED_METHODS = Set['*'].freeze
      MONOTONIC_CLOCK_NS = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond) }
      TOTAL_NS = ::Concurrent::AtomicFixnum.new(0)
      DEPTH_KEY = :aws_ruby_wrapper_execute_time_depth
      private_constant :MONOTONIC_CLOCK_NS, :TOTAL_NS, :DEPTH_KEY

      class << self
        # @return [Integer] total nanoseconds spent in measured calls since the last reset
        def total_execute_time_ns
          TOTAL_NS.value
        end

        def reset_execute_time
          TOTAL_NS.value = 0
        end
      end

      def initialize(_service_container, _props, clock: MONOTONIC_CLOCK_NS)
        @clock = clock
      end

      def subscribed_methods
        SUBSCRIBED_METHODS
      end

      # Subscribed to '*', so the plugin manager also calls these on the connect pipelines. Pass straight through.
      def connect(_host_info, _driver_props, _is_initial_connection, pipeline_callable)
        pipeline_callable.call
      end

      def internal_connect(_host_info, _driver_props, _wrapper_props, _is_initial_connection, pipeline_callable)
        pipeline_callable.call
      end

      # A failed call raises before its time is recorded, so the total only counts calls that returned.
      #
      # A call can run other calls inside it, for example +connection.transaction+ with a block that runs queries,
      # and those pass through this plugin again. Their time is already part of the call around them, so only the
      # outermost call adds to the total. The depth is kept per fiber, since a nested call always runs in the fiber
      # of the call around it.
      def execute(method_name, pipeline_callable, *_args, **_kwargs)
        depth = Thread.current[DEPTH_KEY] || 0
        start = @clock.call
        Thread.current[DEPTH_KEY] = depth + 1
        begin
          result = pipeline_callable.call
        ensure
          Thread.current[DEPTH_KEY] = depth.zero? ? nil : depth
        end
        elapsed_ns = @clock.call - start
        TOTAL_NS.increment(elapsed_ns) if depth.zero?
        logger.debug { "Executed #{method_name} in #{elapsed_ns} nanos (#{elapsed_ns / 1_000_000} ms)." }
        result
      end
    end
  end
end
