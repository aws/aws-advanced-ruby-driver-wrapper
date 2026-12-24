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

require 'concurrent/map'
require_relative '../errors'
require_relative '../host/fastest_response_selector'
require_relative '../host/random_host_selector'
require_relative '../host/host_availability_strategy_factory'
require_relative '../utils/storage/expiration_cache'
require_relative '../host/round_robin_host_selector'
require_relative '../host/weighted_random_host_selector'
require_relative '../logging'
require_relative '../property_definition'
require_relative '../utils/events/host_list_changed_event'

module AwsAdvancedRubyDriverWrapper
  module Services
    class HostService
      include Logging

      DEFAULT_HOST_SELECTORS = {
        Host::RandomHostSelector::STRATEGY_NAME => Host::RandomHostSelector.new,
        Host::RoundRobinHostSelector::STRATEGY_NAME => Host::RoundRobinHostSelector.new,
        Host::WeightedRandomHostSelector::STRATEGY_NAME => Host::WeightedRandomHostSelector.new,
        Host::FastestResponseSelector::STRATEGY_NAME => Host::FastestResponseSelector.new
      }.freeze

      attr_accessor :host_list_provider

      @host_id_cache = Concurrent::Map.new
      # The availability each host was last marked with by any connection in the process, keyed by host URL. A mark
      # expires 5 minutes after it was last set.
      @availability_cache = Utils::Storage::ExpirationCache.new
      # The availability strategy of each host, shared by every connection in the process with the same strategy
      # settings, keyed by host URL and settings.
      @availability_strategies = Concurrent::Map.new
      @strategies = Concurrent::Map.new
      DEFAULT_HOST_SELECTORS.each { |name, selector| @strategies[name] = selector }

      def initialize(service_container)
        @service_container = service_container
        @all_hosts = []
        @host_list_provider = nil
      end

      class << self
        attr_reader :host_id_cache, :availability_cache, :availability_strategies

        def clear_id_cache
          @host_id_cache.clear
        end

        # Forgets every host availability mark and availability strategy state in the process.
        def clear_availability_caches
          @availability_cache.clear
          @availability_strategies.clear
        end

        # Register a non-default host selector. The selector is shared by every HostService in the process,
        # so it must be safe to call from multiple threads.
        #
        # Strategy names are case-insensitive: they are normalized here and in #host_selector, so a
        # selector registered as 'LeastLag' is found when a connection names 'leastlag'.
        #
        # @param name [String] strategy name
        # @param selector [#select_host] any object responding to select_host(hosts, role, props). +props+ is the
        #   connection's wrapper properties, keyed by Symbol; it is shared with the connection, so treat it as read-only.
        def register_host_selector(name, selector)
          normalized = normalize_strategy(name)
          raise Errors::AwsError, "Cannot override default host selection strategy: '#{name}'" if DEFAULT_HOST_SELECTORS.key?(normalized)

          @strategies[normalized] = selector
        end

        # @param name [String] strategy name
        # @return [#select_host, nil] the registered selector, or nil if the name is unknown
        def host_selector(name)
          @strategies[normalize_strategy(name)]
        end

        # Raises when no selector is registered under the given strategy name. Plugins call this when
        # they are constructed, because they treat a selection failure during connect or failover as
        # "no eligible host", which would otherwise hide a misspelled strategy.
        #
        # @param name [String] strategy name
        # @param props [Hash, Concurrent::Map, nil] the connection's wrapper properties. A selector that responds to
        #   +validate_props!+ (fastest_response, which needs its plugin) is checked against them.
        def validate_strategy!(name, props = nil)
          selector = host_selector(name)
          raise unsupported_strategy_error(name) if selector.nil?

          selector.validate_props!(props) if !props.nil? && selector.respond_to?(:validate_props!)
        end

        def normalize_strategy(name)
          name.to_s.strip.downcase
        end

        # @param name [String] the strategy name as configured, reported without normalization
        # @return [Errors::AwsError]
        def unsupported_strategy_error(name)
          Errors::AwsError.new(
            "Unsupported host selection strategy: '#{name}'. Registered strategies: #{@strategies.keys.sort.join(', ')}. " \
            'Register a custom strategy with AwsAdvancedRubyDriverWrapper::Services::HostService.register_host_selector ' \
            'before opening a connection that uses it.'
          )
        end

        # Removes every non-default host selector. For testing only.
        # @api private
        def reset_host_selectors
          # Snapshot the names first rather than iterating the map while deleting from it.
          custom_names = @strategies.keys.reject { |name| DEFAULT_HOST_SELECTORS.key?(name) }
          custom_names.each { |name| @strategies.delete(name) }
        end
      end

      # @param hosts [Array<Host::HostInfo>]
      # @param role [Symbol, nil]
      # @param strategy [String]
      # @param props [Hash, nil] the properties handed to the selector, defaulting to the connection's wrapper
      #   properties so that strategy settings such as round robin weights apply.
      # @return [Host::HostInfo]
      def select_host(hosts, role, strategy, props = nil)
        selector = self.class.host_selector(strategy)
        raise self.class.unsupported_strategy_error(strategy) if selector.nil?

        props ||= @service_container.connection_service&.wrapper_props
        selector.select_host(hosts, role, props).tap do
          # Callers often select from only some of the hosts, such as the readers left to try during failover, so a
          # selector that checks its configured weights is given the whole topology instead.
          selector.warn_unmatched_weights(@all_hosts, props) if selector.respond_to?(:warn_unmatched_weights)
        end
      end

      # @return [Array<Host::HostInfo>] all hosts in the topology, including blocked/unavailable
      attr_reader :all_hosts

      # @return [Array<Host::HostInfo>] hosts filtered by allowed/blocked rules from the custom endpoint plugin
      def hosts
        rules = @service_container.storage_service.get_if_registered(
          :custom_endpoint_allowed_blocked,
          @service_container.connection_service.initial_host_info&.url
        )
        return @all_hosts if rules.nil?

        allowed = rules[:allowed]
        blocked = rules[:blocked]
        required_role = rules[:required_role]

        hosts = @all_hosts
        hosts = hosts.select { |h| allowed.include?(h.id) } if allowed
        hosts = hosts.reject { |h| h.id && blocked.include?(h.id) } if blocked
        hosts = hosts.select { |h| h.role == required_role } if required_role
        hosts
      end

      # Updates the availability of a host in the internal host list.
      #
      # @param host_info [HostInfo] the host whose availability has been determined
      # @param availability [Symbol] the new availability status, e.g. :available or :unavailable
      def set_availability(host_info, availability)
        host = @all_hosts.find { |h| (host_info.id && h.id == host_info.id) || h.host.casecmp?(host_info.host) }
        return if host.nil?

        # Keyed by the matched topology host, whose URL refreshed hosts are looked up by. The caller's URL can differ,
        # for example when it has no port. The mark is shared before the strategy records it, so that a refresh by
        # another connection in between doesn't see an older available mark and count this failure a second time.
        self.class.availability_cache.put(host.url, availability)
        host.availability = availability
      end

      # Refresh the host list from the host list provider.
      def refresh_host_list
        update_host_list(@host_list_provider&.refresh)
      end

      # Force a refresh of the host list, bypassing any caching.
      #
      # @param verify_writer [Boolean]
      # @param timeout_sec [Float]
      # @return [Boolean] whether the refresh was successful
      def force_refresh_host_list?(verify_writer: false, timeout_sec: 5.0)
        updated_hosts = @host_list_provider&.force_refresh(verify_writer, timeout_sec)
        return false if updated_hosts.nil?

        update_host_list(updated_hosts)
        true
      end

      # Identify which host in the topology a given connection belongs to.
      #
      # @param connection [Object]
      # @param connection_host_info [Host::HostInfo, nil] the host info used to establish the connection
      # @return [Host::HostInfo, nil]
      def identify_host(connection, connection_host_info = nil)
        return find_host(*query_id_and_name(connection)) if connection_host_info.nil?

        url_type = Utils::RdsUtils.identify_rds_type(connection_host_info&.host)
        case url_type
        when Utils::RdsUrlType::RDS_INSTANCE
          connection_host_info
        when Utils::RdsUrlType::IP_ADDRESS, Utils::RdsUrlType::OTHER
          get_cached_host_info(connection, connection_host_info)
        else
          find_host(*query_id_and_name(connection))
        end
      end

      private

      # Takes copies of the provider's current hosts, even when they equal the current ones: HostInfo#== compares
      # only host, port and role, and the topology monitor replaces the hosts with new, available ones on each update.
      # Subscribers are told (see Utils::Events::HostListChangedEvent) only when the hosts differ by that comparison.
      def update_host_list(updated_hosts)
        return if updated_hosts.nil?

        changed = updated_hosts != @all_hosts
        @all_hosts = own_copies(updated_hosts)
        publish_host_list_changed if changed
      end

      # A subscriber that fails must not break the connection that refreshed the list, and the publisher already logs
      # subscriber errors, so only a failure to publish is handled here.
      def publish_host_list_changed
        publisher = @service_container.event_publisher
        wrapper_props = @service_container.connection_service&.wrapper_props
        return if publisher.nil? || wrapper_props.nil?

        publisher.publish(
          Utils::Events::HostListChangedEvent.new(cluster_id: PropertyDefinition::CLUSTER_ID.get_string(wrapper_props))
        )
      rescue StandardError => e
        logger.warn { "Failed to publish the host list change: #{e.message}" }
      end

      # Returns copies of the given hosts, with the availability marks of the process restored on them.
      #
      # The hosts from a host list provider can be shared by every connection to the cluster, and are replaced on
      # each topology update, so this service works on copies of its own and never writes to the provider's hosts.
      # The copies are made on every refresh, so that availability the topology monitor sets on the provider's
      # hosts, and marks other connections have set since the last refresh, are seen.
      #
      # When an availability strategy is configured, the copies share one strategy per host with every connection
      # in the process that has the same strategy settings, so its backoff state survives refreshes and a failure
      # found by one connection is backed off by all of them. Otherwise the copies keep the pass-through strategy.
      def own_copies(hosts)
        props = @service_container.connection_service&.wrapper_props
        settings = Host::HostAvailabilityStrategyFactory.settings(props)
        hosts.map do |host|
          copy = host.deep_dup
          unless settings.empty?
            copy.availability_strategy = self.class.availability_strategies.compute_if_absent([copy.url, settings]) do
              Host::HostAvailabilityStrategyFactory.create(props)
            end
          end
          availability = self.class.availability_cache.get(copy.url) || host.raw_availability
          # A mark found on a refresh is not a new finding about the host, so it is restored without being counted
          # as one. The strategy decides whether it shows a change it should record. Reading the mark and observing it
          # are separate steps, so a mark another connection changes in between can be observed late, for example
          # an unavailable mark replaced by a success can still be counted as a failure. The window is small, so this
          # is accepted rather than locking across every connection's refresh.
          copy.availability_strategy&.observe_availability(availability)
          copy.raw_availability = availability
          copy
        end
      end

      def get_cached_host_info(connection, connection_host_info)
        host = connection_host_info.host
        instance_id, instance_name = self.class.host_id_cache.compute_if_absent(host) do
          query_id_and_name(connection)
        end
        find_host(instance_id, instance_name)
      end

      def query_id_and_name(connection)
        dialect_service = @service_container.dialect_service
        dialect_service.with_query_timeout(connection, close_on_timeout: false) do
          dialect_service.db_dialect.instance_identity(connection)
        end
      rescue StandardError
        [nil, nil]
      end

      def find_host(instance_id, instance_name)
        topology = @host_list_provider&.refresh
        return nil if topology.nil? || topology.empty?

        topology.find { |h| h.id == instance_id || h.host == instance_name }
      end
    end
  end
end
