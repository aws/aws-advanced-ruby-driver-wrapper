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

require_relative 'host_availability'
require_relative 'host_availability_strategy'

module AwsAdvancedRubyDriverWrapper
  module Host
    # A host availability strategy that lets an unavailable host be retried after a backoff period.
    #
    # While a host is marked {HostAvailability::UNAVAILABLE}, it is reported as unavailable until its backoff
    # period ends, then as available so that host selectors try it again. Each time a retry fails, the backoff
    # period doubles: it lasts +initial_backoff_time_sec * 2**(n - 1)+ seconds, where +n+ is the number of failures
    # in a row, so the first backoff period lasts +initial_backoff_time_sec+. Once +n+ reaches +max_retries+, the
    # host is reported as unavailable until it is marked available again, which resets +n+ to 0.
    #
    # One instance can be shared by every connection to the host, so a failure reported while the host is backing
    # off and still marked unavailable, for example by another connection that tried the host at the same time, is
    # not counted again and does not extend the period. A failure reported after a refresh showed the host as
    # available again, for example once its unavailable mark expired, is a new retry and is counted.
    #
    # A host's unavailable mark expires on the first host list refresh at least 5 minutes after it was last set. The
    # host then reads as available, so host selectors retry it, but the strategy keeps its count of failures in a
    # row: if the retry fails, it is counted as the next failure and the host backs off for longer. If the retry
    # succeeds, the connection marks the host available, which resets the count. So in practice, a backoff period
    # lasts at most 5 minutes, and a host that has reached +max_retries+ is retried on that refresh.
    #
    # The strategy does not check hosts itself: whoever connects to the host marks it available or unavailable.
    # One instance tracks one host. It is safe to use from multiple threads.
    class ExponentialBackoffHostAvailabilityStrategy < HostAvailabilityStrategy
      NAME = 'exponential_backoff'
      DEFAULT_MAX_RETRIES = 5
      DEFAULT_INITIAL_BACKOFF_TIME_SEC = 60.0

      attr_reader :max_retries, :initial_backoff_time_sec

      # @param max_retries [Integer] the number of failures in a row before the host is no longer retried after a
      #   backoff period, so the host is retried at most +max_retries - 1+ times that way. Must be at least 1; 1
      #   disables those retries.
      # @param initial_backoff_time_sec [Numeric] the base backoff period in seconds. Must be positive.
      # @raise [ArgumentError] if either value is out of range.
      def initialize(max_retries: DEFAULT_MAX_RETRIES, initial_backoff_time_sec: DEFAULT_INITIAL_BACKOFF_TIME_SEC)
        super()
        unless max_retries.is_a?(Integer) && max_retries >= 1
          raise ArgumentError, "max_retries must be an integer greater than or equal to 1, got: #{max_retries.inspect}"
        end
        unless initial_backoff_time_sec.is_a?(Numeric) && initial_backoff_time_sec.positive?
          raise ArgumentError, "initial_backoff_time_sec must be a positive number, got: #{initial_backoff_time_sec.inspect}"
        end

        @max_retries = max_retries
        @initial_backoff_time_sec = initial_backoff_time_sec
        @unavailable_count = 0
        @last_changed = monotonic_now
        @last_observed = HostAvailability::AVAILABLE
        @mutex = Mutex.new
      end

      # @param raw_host_availability [Symbol] the availability the host was last marked with.
      # @return [Symbol] {HostAvailability::AVAILABLE} if the host is available or its backoff period has ended,
      #   otherwise {HostAvailability::UNAVAILABLE}.
      def host_availability(raw_host_availability)
        return HostAvailability::AVAILABLE if raw_host_availability == HostAvailability::AVAILABLE

        @mutex.synchronize do
          return HostAvailability::UNAVAILABLE if @unavailable_count >= @max_retries
          return HostAvailability::AVAILABLE unless within_backoff_period?
        end

        raw_host_availability
      end

      # Records that a connection found the host available or unavailable.
      #
      # Available resets the count of failures in a row. Unavailable counts a failure and starts a new backoff
      # period, unless the host has reached +max_retries+, or is backing off and was last seen as unavailable.
      #
      # @param host_availability [Symbol] {HostAvailability::AVAILABLE} or {HostAvailability::UNAVAILABLE}.
      def host_availability=(host_availability)
        @mutex.synchronize { record(host_availability) }
      end

      # Records the availability a host list refresh shows for the host.
      #
      # Only a change to unavailable is recorded, as a failure: a refresh that shows the same unavailable mark again
      # is not a new failure. A change to available is not recorded either, because the topology builds every host
      # as available, so a host reads as available whenever nothing has marked it otherwise, for example once its
      # unavailable mark has expired, even if it is still down. Recording that would reset the count of failures in
      # a row each time a mark expires. Only a connection that finds the host available, through
      # {#host_availability=}, resets it.
      #
      # @param host_availability [Symbol] {HostAvailability::AVAILABLE} or {HostAvailability::UNAVAILABLE}.
      def observe_availability(host_availability)
        @mutex.synchronize do
          if host_availability == HostAvailability::UNAVAILABLE && @last_observed != HostAvailability::UNAVAILABLE
            record(host_availability)
          else
            @last_observed = host_availability
          end
        end
      end

      private

      # Requires @mutex.
      def record(host_availability)
        if host_availability == HostAvailability::AVAILABLE
          @unavailable_count = 0
          @last_changed = monotonic_now
        elsif @unavailable_count < @max_retries && !duplicate_failure?
          @unavailable_count += 1
          @last_changed = monotonic_now
        end
        @last_observed = host_availability
      end

      # Whether a failure repeats one already counted: the host is backing off, and nothing has shown it as available
      # since. Requires @mutex.
      def duplicate_failure?
        @unavailable_count.positive? && @last_observed == HostAvailability::UNAVAILABLE && within_backoff_period?
      end

      # Before the first failure is counted, for example right after a reset, the period is the base one.
      # Requires @mutex.
      def within_backoff_period?
        doublings = [@unavailable_count - 1, 0].max
        # A Float power, so that a huge max_retries overflows to Infinity rather than to an out-of-range Integer.
        monotonic_now <= @last_changed + ((2.0**doublings) * @initial_backoff_time_sec)
      end

      def monotonic_now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
