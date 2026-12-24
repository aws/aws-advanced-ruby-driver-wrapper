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

require 'concurrent/set'
require_relative '../logging'

module AwsAdvancedRubyDriverWrapper
  module Host
    # Parses and validates host weights configured as a comma-separated list of `<host>:<weight>` pairs,
    # for example `instance-1:1,instance-2:4`.
    module HostWeightPairs
      MIN_WEIGHT = 1
      PAIR_PATTERN = %r{\A(?<host>[^:/?#]*):(?<weight>\d*)\z}
      WEIGHT_PATTERN = /\A\d+\z/

      # The [property name, configured value, cluster ID] triples {warn_unmatched} has already checked, whether or not
      # it warned.
      CHECKED_VALUES = Concurrent::Set.new
      private_constant :CHECKED_VALUES

      module_function

      # @param value [String, nil] the configured pairs. nil or an empty string configures no weights.
      # @param name [String, Symbol] the property name, used in the error message.
      # @return [Hash{String => Integer}] the weight of each named host.
      # @raise [ArgumentError] if a pair is malformed or a weight is less than {MIN_WEIGHT}.
      def parse(value, name = 'host weight pairs')
        value.to_s.split(',').to_h do |pair|
          match = PAIR_PATTERN.match(pair)
          host = match && match[:host].strip
          weight = match && match[:weight]
          raise invalid_pairs_error(name, value) if host.nil? || host.empty? || weight.empty? || weight.to_i < MIN_WEIGHT

          [host, weight.to_i]
        end
      end

      # @param value [String, Integer, nil] the configured weight. nil or an empty string means {MIN_WEIGHT}.
      # @param name [String, Symbol] the property name, used in the error message.
      # @return [Integer]
      # @raise [ArgumentError] if the weight is not an integer of at least {MIN_WEIGHT}. Like the weights in {parse},
      #   it must be plain decimal digits: surrounding whitespace, signs, and underscores are rejected.
      def parse_weight(value, name = 'default weight')
        return MIN_WEIGHT if value.nil? || value.to_s.empty?

        weight = value.to_s.match?(WEIGHT_PATTERN) ? value.to_s.to_i : nil
        unless weight && weight >= MIN_WEIGHT
          raise ArgumentError, "#{name} must be an integer greater than or equal to #{MIN_WEIGHT}, got: #{value.inspect}"
        end

        weight
      end

      # Logs a warning when configured weights name hosts that match no instance ID or host name in the cluster
      # topology, since their weights then have no effect, for example because of a typo. Each property value is
      # checked only once per cluster, against its topology at the time, so later selections cost a single set lookup;
      # hosts that join or leave the cluster afterwards aren't re-checked. Only hosts discovered from the topology carry
      # an instance ID, so until one is present (for example before the topology is first loaded) nothing is checked,
      # rather than reporting every name.
      #
      # @param value [String, nil] the configured property value. nil or an empty string configures no weights.
      # @param topology [Array<HostInfo>] every host in the cluster, not only the ones a selection is made from.
      # @param name [String, Symbol] the property name, used in the warning.
      # @param cluster_id [String, nil] the cluster the topology belongs to, so each cluster using a value is checked.
      # @raise [ArgumentError] if +value+ is malformed, as {parse} does.
      def warn_unmatched(value, topology, name, cluster_id: nil)
        checked_key = [name.to_s, value.to_s, cluster_id]
        return if value.to_s.empty? || CHECKED_VALUES.include?(checked_key) || topology.none?(&:id)

        # Parsed before the value is claimed, so a malformed value raises every time rather than only the first.
        weights = parse(value, name)
        # Claimed before checking, so that only one of several threads selecting at once does the check.
        return unless CHECKED_VALUES.add?(checked_key)

        known = topology.flat_map { |host| [host.id, host.host] }.compact.to_set(&:downcase)
        unmatched = weights.keys.reject { |host| known.include?(host.downcase) }
        return if unmatched.empty?

        AwsAdvancedRubyDriverWrapper.logger.warn(
          "#{name} names hosts that are not in the current cluster topology, so their weights have no effect: " \
          "#{unmatched.join(', ')}. Known instance IDs (host names are also accepted): " \
          "#{topology.filter_map(&:id).sort.join(', ')}. Names are matched case-insensitively."
        )
      end

      # Forgets which configured values {warn_unmatched} has checked, so they are checked, and warned about, again.
      def clear_checked_values
        CHECKED_VALUES.clear
      end

      def invalid_pairs_error(name, value)
        ArgumentError.new(
          "#{name} must be a comma-separated list of <host>:<weight> pairs, where each weight is an integer " \
          "greater than or equal to #{MIN_WEIGHT}, got: #{value.inspect}"
        )
      end
      private_class_method :invalid_pairs_error
    end
  end
end
