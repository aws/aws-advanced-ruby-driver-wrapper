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
require_relative '../host/random_host_selector'
require_relative '../host/host_availability_strategy_factory'

module AwsAdvancedRubyDriverWrapper
  module Services
    class HostService
      DEFAULT_HOST_SELECTORS = {
        Host::RandomHostSelector::STRATEGY_NAME => Host::RandomHostSelector.new
      }.freeze

      attr_accessor :host_list_provider

      @host_id_cache = Concurrent::Map.new
      @strategies = Concurrent::Map.new
      DEFAULT_HOST_SELECTORS.each { |name, selector| @strategies[name] = selector }

      def initialize(service_container)
        @service_container = service_container
        @all_hosts = []
        @availability_cache = Utils::Storage::ExpirationCache.new
        @availability_strategies = Concurrent::Map.new
        @last_seen_raw_availability = Concurrent::Map.new
        @host_list_provider = nil
      end

      class << self
        attr_reader :host_id_cache

        def clear_id_cache
          @host_id_cache.clear
        end

        # Register a non-default host selector. The selector is shared by every HostService in the process,
        # so it must be safe to call from multiple threads.
        #
        # Strategy names are case-insensitive: they are normalized here and in #host_selector, so a
        # selector registered as 'LeastLag' is found when a connection names 'leastlag'.
        #
        # @param name [String] strategy name
        # @param selector [#select_host] any object responding to select_host(hosts, role, props)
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
        def validate_strategy!(name)
          raise unsupported_strategy_error(name) if host_selector(name).nil?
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
      # @param props [Hash, nil]
      # @return [Host::HostInfo]
      def select_host(hosts, role, strategy, props = nil)
        selector = self.class.host_selector(strategy)
        raise self.class.unsupported_strategy_error(strategy) if selector.nil?

        selector.select_host(hosts, role, props)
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

        host.availability = availability
        @last_seen_raw_availability[host.url] = availability if availability_strategy_configured?
        # Keyed by the matched topology host, whose URL refreshed hosts are looked up by. The caller's URL can differ,
        # for example when it has no port.
        @availability_cache.put(host.url, availability)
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

      def update_host_list(updated_hosts)
        return if updated_hosts.nil?

        if availability_strategy_configured?
          @all_hosts = hosts_with_availability_strategies(updated_hosts)
          return
        end

        # Always take the provider's current hosts, even when they equal the current ones: HostInfo#== compares only
        # host, port and role, and the topology monitor replaces the hosts with new, available ones on each update.
        # Keeping the old hosts would keep an unavailable mark on them after it expired from the cache.
        apply_cached_availability(updated_hosts)
        @all_hosts = updated_hosts
      end

      def apply_cached_availability(hosts)
        hosts.each do |host|
          availability = @availability_cache.get(host.url)
          next if availability.nil?

          host.availability = availability
        end
      end

      def availability_strategy_configured?
        Host::HostAvailabilityStrategyFactory.configured?(@service_container.connection_service&.wrapper_props)
      end

      # Returns copies of the given hosts, each with this service's availability strategy for its URL.
      #
      # The hosts from a host list provider can be shared by every connection to the cluster, and are replaced on
      # each topology update, so this service works on copies of its own: each URL keeps one strategy for the life
      # of the service, and its backoff state survives refreshes. The copies are made on every refresh, so that
      # availability the topology monitor sets on the provider's hosts is still seen.
      def hosts_with_availability_strategies(hosts)
        props = @service_container.connection_service&.wrapper_props
        hosts.map do |host|
          copy = host.deep_dup
          copy.availability_strategy = @availability_strategies.compute_if_absent(copy.url) do
            Host::HostAvailabilityStrategyFactory.create(props)
          end
          restore_availability(copy, @availability_cache.get(copy.url) || host.raw_availability)
          copy
        end
      end

      # Tells the host's strategy that the host became unavailable only the first time that is seen, so that a
      # refresh neither counts the same failure again nor restarts its backoff period.
      #
      # A host seen as available again is not reported to the strategy, because on a refreshed host that is not
      # evidence that the host works. The topology builds every host as available, so a host reads as available
      # whenever nothing has marked it otherwise, for example once its cached unavailable mark has expired after
      # 5 minutes, even if the host is still down. Reporting that would reset the strategy's count of failures in a
      # row each time the mark expires, so the next backoff period would start over at the shortest one, and with the
      # default settings max_retries would never be reached. The host is still usable right away, since the strategy
      # reports a host with a raw availability of available as available whatever its count. Only a successful
      # connection, through {#set_availability}, resets the count.
      def restore_availability(host, availability)
        newly_unavailable = availability == Host::HostAvailability::UNAVAILABLE &&
                            @last_seen_raw_availability[host.url] != Host::HostAvailability::UNAVAILABLE
        @last_seen_raw_availability[host.url] = availability
        if newly_unavailable
          host.availability = availability
        else
          host.raw_availability = availability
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
