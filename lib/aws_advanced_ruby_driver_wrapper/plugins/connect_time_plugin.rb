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
    # Measures how long it takes to open each connection, through +connect+ and +internal_connect+
    # alike, and logs it at debug level. Enabled with the +connect_time+ plugin code.
    #
    # The time of every successful connection attempt is also added to a total shared by every
    # connection in the process, which {.total_connect_time_ns} reads and {.reset_connect_time} clears.
    # A benchmark can reset the total, run an operation, and subtract the total from the operation's
    # elapsed time to see how much of it was spent outside of opening connections.
    #
    # Only the time spent in the plugins that run after this one and in the driver is measured. The
    # plugin runs right after the plugin listed before it in +wrapper_plugins+, while plugins with a
    # fixed place in the order (such as +failover+) keep their place wherever they are listed.
    class ConnectTimePlugin
      include Logging

      SUBSCRIBED_METHODS = Set['connect', 'internal_connect'].freeze
      DEPTH_KEY = :aws_ruby_wrapper_connect_time_depth
      private_constant :DEPTH_KEY

      @total_connect_time_ns = ::Concurrent::AtomicFixnum.new(0)

      class << self
        # @return [Integer] the time, in nanoseconds, spent opening connections since the total was last reset
        def total_connect_time_ns
          @total_connect_time_ns.value
        end

        # Sets the total connection time back to zero.
        def reset_connect_time
          @total_connect_time_ns.value = 0
        end

        # @param elapsed_ns [Integer]
        # @api private
        def add_connect_time(elapsed_ns)
          @total_connect_time_ns.increment(elapsed_ns)
        end
      end

      def initialize(_service_container, _props); end

      def subscribed_methods
        SUBSCRIBED_METHODS
      end

      def connect(_host_info, _driver_props, _is_initial_connection, pipeline_callable)
        timed(pipeline_callable)
      end

      def internal_connect(_host_info, _driver_props, _wrapper_props, _is_initial_connection, pipeline_callable)
        timed(pipeline_callable)
      end

      private

      # A failed attempt raises before its time is recorded, so the total only counts connections that opened.
      #
      # Some plugins open a connection from inside their own connect, for example to retry on another
      # host, and that attempt passes through this plugin again. Its time is already part of the
      # attempt around it, so only the outermost attempt adds to the total. The depth is kept per
      # fiber, since a nested attempt always runs in the fiber of the attempt around it.
      def timed(pipeline_callable)
        depth = Thread.current[DEPTH_KEY] || 0
        start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        Thread.current[DEPTH_KEY] = depth + 1
        begin
          conn = pipeline_callable.call
        ensure
          Thread.current[DEPTH_KEY] = depth.zero? ? nil : depth
        end
        elapsed_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond) - start_ns

        self.class.add_connect_time(elapsed_ns) if depth.zero?
        logger.debug { "Connected in #{elapsed_ns} nanos (#{elapsed_ns / 1_000_000} ms)." }
        conn
      end
    end
  end
end
