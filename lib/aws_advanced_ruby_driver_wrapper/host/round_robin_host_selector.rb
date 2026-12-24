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
require_relative '../utils/storage/expiration_cache'

module AwsAdvancedRubyDriverWrapper
  module Host
    # Selects the eligible hosts in turn, in order of host name. A host with a weight of N is selected N times in
    # a row before the cycle moves on to the next host. Weights are configured with
    # {PropertyDefinition::ROUND_ROBIN_HOST_WEIGHT_PAIRS}, keyed by instance ID or host name and matched
    # case-insensitively, since both are; any other host gets {PropertyDefinition::ROUND_ROBIN_DEFAULT_WEIGHT}.
    #
    # The position in the cycle is shared process-wide by every caller that selects from an overlapping set of
    # hosts, and is forgotten after {CACHE_TTL_SEC} without a selection. Every connection to a cluster should use the
    # same weight settings: a selection made with different host weights than the last one restarts the shared cycle.
    class RoundRobinHostSelector
      STRATEGY_NAME = 'round_robin'
      CACHE_TTL_SEC = 600 # 10 minutes

      # The position in the cycle for one cluster, and the weights it was configured with. The `*_value` fields
      # hold the raw property values the weights were parsed from, so a change in configuration can be detected.
      ClusterState = Struct.new(
        :last_host, :weights, :default_weight, :remaining_weight, :weight_pairs_value, :default_weight_value
      )

      # Guards every read and write of a ClusterState, which is shared between threads.
      LOCK = Mutex.new
      private_constant :LOCK

      # Maps each host name to the ClusterState of its cluster. Every host of a cluster maps to the same instance.
      @cluster_states = Utils::Storage::ExpirationCache.new(ttl: CACHE_TTL_SEC)

      class << self
        # @api private
        attr_reader :cluster_states

        # Forgets the position in the cycle and the parsed weights of every cluster.
        def clear_cache
          LOCK.synchronize { @cluster_states.clear }
        end
      end

      # Selects the next available host matching the requested role.
      #
      # @param hosts [Array<HostInfo>] list of available hosts to pick from.
      # @param role [Symbol, nil] the desired host role, or nil for no preference.
      # @param props [Hash, Concurrent::Map, nil] connection properties holding the round robin weights.
      # @return [HostInfo, nil] the selected host, or nil if no hosts are eligible.
      # @raise [ArgumentError] if the configured weights are invalid.
      def select_host(hosts, role, props = nil)
        eligible_hosts = hosts
                         .select { |host| (role.nil? || host.role == role) && host.availability == HostAvailability::AVAILABLE }
                         .sort_by(&:host)
        return nil if eligible_hosts.empty?

        LOCK.synchronize do
          state = cluster_state_for(eligible_hosts, props)
          state.last_host = next_host(state, eligible_hosts)
        end
      end

      # Checks, once per configured value and +cluster_id+, whether the weights in +props+ name hosts that match no
      # instance ID or host name in +topology+, and logs a warning if so. Called with the whole topology, since a
      # selection may be made from only some of its hosts.
      #
      # @param topology [Array<HostInfo>] every host in the cluster.
      # @param props [Hash, Concurrent::Map, nil] connection properties holding the round robin weights.
      def warn_unmatched_weights(topology, props)
        return if props.nil?

        property = PropertyDefinition::ROUND_ROBIN_HOST_WEIGHT_PAIRS
        cluster_id = PropertyDefinition::CLUSTER_ID.get_string(props)
        HostWeightPairs.warn_unmatched(property.get(props), topology, property.name, cluster_id:)
      end

      private

      def next_host(state, eligible_hosts)
        last_index = state.last_host && eligible_hosts.rindex { |host| host.host == state.last_host.host }

        # Stay on the last host until its weight is used up, unless it is no longer eligible.
        return eligible_hosts[last_index].tap { state.remaining_weight -= 1 } if last_index && state.remaining_weight.positive?

        target = last_index ? eligible_hosts[(last_index + 1) % eligible_hosts.size] : eligible_hosts.first
        weight = state.weights.fetch(target.id&.downcase) { state.weights.fetch(target.host.downcase, state.default_weight) }
        state.remaining_weight = weight - 1
        target
      end

      # Finds the ClusterState already shared by any of the hosts, or creates one, and maps every host to it. Mapping
      # every host on each selection also renews the cache entries, and adds hosts that joined the cluster.
      def cluster_state_for(hosts, props)
        cache = self.class.cluster_states
        state = hosts.lazy.filter_map { |host| cache.get(host.host) }.first ||
                ClusterState.new(nil, {}, HostWeightPairs::MIN_WEIGHT, 0, nil, nil)
        apply_config(state, props)
        hosts.each { |host| cache.put(host.host, state) }
        state
      end

      # Re-parses the weights when the configured values differ from the ones the state was built from. An unset
      # property leaves the current weights in place. New host weights also restart the cycle. Both values are
      # parsed before either is applied, so an invalid value leaves the state unchanged.
      def apply_config(state, props)
        return if props.nil?

        weight_pairs = changed_value(PropertyDefinition::ROUND_ROBIN_HOST_WEIGHT_PAIRS, props, state.weight_pairs_value)
        default_weight = changed_value(PropertyDefinition::ROUND_ROBIN_DEFAULT_WEIGHT, props, state.default_weight_value)
        weights = weight_pairs &&
                  HostWeightPairs.parse(weight_pairs, PropertyDefinition::ROUND_ROBIN_HOST_WEIGHT_PAIRS.name).transform_keys(&:downcase)
        parsed_default = default_weight && HostWeightPairs.parse_weight(default_weight, PropertyDefinition::ROUND_ROBIN_DEFAULT_WEIGHT.name)

        if weights
          state.weights = weights
          state.weight_pairs_value = weight_pairs
          state.last_host = nil
          state.remaining_weight = 0
        end
        return unless parsed_default

        state.default_weight = parsed_default
        state.default_weight_value = default_weight
      end

      # The property's default is ignored, so a caller that leaves a property unset keeps the value another caller
      # configured, rather than resetting it to the default.
      #
      # @return [String, nil] the configured value of +property+, or nil if it is unset or equal to +last_value+
      def changed_value(property, props, last_value)
        value = property.get(props, default: nil)&.to_s
        value unless value.nil? || value == last_value
      end
    end
  end
end
