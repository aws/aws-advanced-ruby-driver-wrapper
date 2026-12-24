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
require_relative 'host_weight_pairs'
require_relative '../property_definition'

module AwsAdvancedRubyDriverWrapper
  module Host
    # Selects an eligible host at random, with a probability proportional to its weight. Weights are configured
    # with {PropertyDefinition::WEIGHTED_RANDOM_HOST_WEIGHT_PAIRS}, keyed by instance ID or host name and matched
    # case-insensitively, since both are; any other host gets {PropertyDefinition::WEIGHTED_RANDOM_DEFAULT_WEIGHT}.
    # With no host weights configured, every eligible host is equally likely to be selected.
    #
    # The selector holds no state between selections, so one instance can be shared by every thread.
    class WeightedRandomHostSelector
      STRATEGY_NAME = 'weighted_random'

      # @param random [#rand] the source of randomness, replaceable for tests. The default is Ruby's default
      #   generator, which is reseeded in forked child processes; a +Random+ instance created before a fork would
      #   make every forked worker draw the same rolls.
      def initialize(random: Random)
        @random = random
      end

      # Selects a random available host matching the requested role, weighted by the configured host weights.
      #
      # @param hosts [Array<HostInfo>] list of available hosts to pick from.
      # @param role [Symbol, nil] the desired host role, or nil for no preference.
      # @param props [Hash, Concurrent::Map, nil] connection properties holding the host weights.
      # @return [HostInfo, nil] the selected host, or nil if no hosts are eligible.
      # @raise [ArgumentError] if the configured weights are invalid.
      def select_host(hosts, role, props = nil)
        eligible_hosts = hosts.select { |host| (role.nil? || host.role == role) && host.availability == HostAvailability::AVAILABLE }
        return nil if eligible_hosts.empty?

        props ||= {}
        weights = host_weights(props)
        default_weight = default_weight(props)
        weighted_hosts = eligible_hosts.map do |host|
          [host, weights.fetch(host.id&.downcase) { weights.fetch(host.host.downcase, default_weight) }]
        end

        # Walk the cumulative weights until the roll, drawn from [0, total weight), falls within a host's share.
        roll = @random.rand(weighted_hosts.sum(&:last))
        weighted_hosts.each do |host, weight|
          return host if roll < weight

          roll -= weight
        end
        nil
      end

      # Checks, once per configured value and +cluster_id+, whether the weights in +props+ name hosts that match no
      # instance ID or host name in +topology+, and logs a warning if so. Called with the whole topology, since a
      # selection may be made from only some of its hosts.
      #
      # @param topology [Array<HostInfo>] every host in the cluster.
      # @param props [Hash, Concurrent::Map, nil] connection properties holding the host weights.
      def warn_unmatched_weights(topology, props)
        return if props.nil?

        property = PropertyDefinition::WEIGHTED_RANDOM_HOST_WEIGHT_PAIRS
        cluster_id = PropertyDefinition::CLUSTER_ID.get_string(props)
        HostWeightPairs.warn_unmatched(property.get(props), topology, property.name, cluster_id:)
      end

      private

      # @return [Hash{String => Integer}] the configured weights, keyed by lowercase instance ID or host name
      def host_weights(props)
        property = PropertyDefinition::WEIGHTED_RANDOM_HOST_WEIGHT_PAIRS
        HostWeightPairs.parse(property.get(props), property.name).transform_keys(&:downcase)
      end

      def default_weight(props)
        property = PropertyDefinition::WEIGHTED_RANDOM_DEFAULT_WEIGHT
        HostWeightPairs.parse_weight(property.get(props), property.name)
      end
    end
  end
end
