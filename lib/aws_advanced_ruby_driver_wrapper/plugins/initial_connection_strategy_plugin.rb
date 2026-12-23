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
require_relative '../host/host_role'
require_relative '../host/host_availability'
require_relative '../logging'
require_relative '../property_definition'
require_relative '../services/host_service'
require_relative '../utils/accessible_regions'
require_relative '../utils/rds_utils'
require_relative '../utils/rds_url_type'

module AwsAdvancedRubyDriverWrapper
  module Plugins
    class InitialConnectionStrategyPlugin
      include Logging

      SUBSCRIBED_METHODS = Set['connect'].freeze

      SUBSTITUTION_STRATEGIES = {
        'writer' => :substitute_writer,
        'reader' => :substitute_reader,
        'any' => :substitute_any,
        'none' => :none
      }.freeze

      VERIFY_ROLES = {
        'writer' => :writer,
        'reader' => :reader,
        'none' => :none
      }.freeze

      attr_reader :subscribed_methods

      def initialize(service_container, props = ::Concurrent::Map.new)
        @service_container = service_container

        @retry_timeout_sec = PropertyDefinition::INITIAL_CONNECTION_RETRY_TIMEOUT_SEC.get_float(props)
        @retry_interval_sec = PropertyDefinition::INITIAL_CONNECTION_RETRY_INTERVAL_SEC.get_float(props)
        @wait_for_topology_sec = PropertyDefinition::INITIAL_CONNECTION_WAIT_FOR_TOPOLOGY_SEC.get_float(props)
        @host_selector_strategy = PropertyDefinition::INITIAL_CONNECTION_HOST_SELECTOR_STRATEGY.get(props)
        Services::HostService.validate_strategy!(@host_selector_strategy, props)
        @accessible_regions = Utils::AccessibleRegions.parse(props)
        @subscribed_methods = SUBSCRIBED_METHODS
        @instance_host_pattern_set = [
          PropertyDefinition::CLUSTER_INSTANCE_HOST_PATTERN,
          PropertyDefinition::GLOBAL_CLUSTER_INSTANCE_HOST_PATTERNS
        ].any? { |property| !property.get(props).to_s.strip.empty? }

        parse_role_props(props)
      end

      def connect(host_info, driver_props, is_initial_connection, pipeline_callable)
        return pipeline_callable.call unless is_initial_connection

        host = host_info&.host
        url_type = Utils::RdsUtils.identify_rds_type(host)

        # Wait for the cluster topology to be discovered before deciding, if the caller opted in.
        wait_for_topology_if_configured(host) if cluster_url?(url_type)

        # Classify a plain writer cluster URL as single-region, global-active, global-inactive, or unresolved.
        classification = url_type == Utils::RdsUrlType::RDS_WRITER_CLUSTER ? classify_writer_cluster(host) : nil
        substitution_strategy = determine_substitution_strategy(url_type, classification)
        role_to_verify = determine_role_to_verify(url_type, classification, substitution_strategy)

        if cluster_url?(url_type)
          return connect_with_retry(host_info, url_type, substitution_strategy, role_to_verify, driver_props, pipeline_callable)
        end

        # A host the wrapper can't classify (IP, custom domain, ...) is substituted, or has its role verified, only when
        # INITIAL_CONNECTION_SUBSTITUTE_HOST or INITIAL_CONNECTION_VERIFY_ROLE is set explicitly. Any other endpoint
        # connects directly to the provided URL.
        return pipeline_callable.call unless unclassified_host?(host_info, url_type)

        role_to_verify = unclassified_host_role_to_verify(role_to_verify, substitution_strategy)
        return pipeline_callable.call if substitution_strategy == :none && role_to_verify.nil?

        unless substitution_strategy == :none
          validate_instance_host_pattern_set(host)
          validate_role_matches_substitution(role_to_verify, substitution_strategy)
          wait_for_topology_if_configured(host)
        end

        connect_with_retry(host_info, url_type, substitution_strategy, role_to_verify, driver_props, pipeline_callable)
      end

      private

      def connect_with_retry(host_info, url_type, substitution_strategy, role_to_verify, driver_props, pipeline_callable)
        deadline = monotonic_time + @retry_timeout_sec
        conn = nil
        success = false
        redirect_error = nil

        begin
          while monotonic_time < deadline
            # Only a redirect failure on the last attempt is reported as the cause of a timeout.
            redirect_error = nil
            candidate_host = resolve_candidate_host(host_info, url_type, substitution_strategy)

            begin
              conn = open_connection_to(
                candidate_host, host_info, substitution_strategy, driver_props, pipeline_callable
              )

              if conn.nil?
                sleep(@retry_interval_sec)
                next
              end

              if role_to_verify.nil?
                success = true
                return conn
              end

              # A candidate the wrapper opened and has not handed out, so it may be closed on timeout.
              conn_role = dialect_service.with_query_timeout(conn, close_on_timeout: true) do
                dialect_service.db_dialect.host_role(conn)
              end
              if conn_role == role_to_verify
                success = true
                return conn
              end

              host_service.force_refresh_host_list?
              if role_to_verify == Host::HostRole::READER && !readers_in_topology?(host_service.all_hosts)
                logger.warn('Reader verification expected but no readers exist in topology; accepting connection with writer role')
                success = true
                return conn
              end

              logger.debug("Connection to #{candidate_host&.host} has role #{conn_role}, expected #{role_to_verify}; retrying")
              close_connection(conn)
              conn = nil
              sleep(@retry_interval_sec)
            rescue StandardError => e
              close_connection(conn)
              conn = nil

              raise if dialect_service.login_error?(e)

              if dialect_service.network_error?(e)
                host_service.set_availability(candidate_host, Host::HostAvailability::UNAVAILABLE) if candidate_host
                # Back off before retrying, as the other retry paths do. Without this, a persistently
                # unreachable topology (e.g. every instance down) busy-loops to the deadline, spinning the
                # CPU and flooding the logs.
                sleep(@retry_interval_sec)
                next
              end

              if dialect_service.read_only_error?(e) && substitution_strategy == :substitute_writer
                sleep(@retry_interval_sec)
                next
              end

              # A plugin further down the pipeline found a reader where the writer is expected and couldn't
              # redirect it. Retry, since DNS may catch up, or the topology become known, before the deadline.
              if e.is_a?(Errors::WriterRedirectFailedError) && role_to_verify == Host::HostRole::WRITER
                redirect_error = e
                logger.debug("Retrying after: #{e.message}")
                sleep(@retry_interval_sec)
                next
              end

              raise
            end
          end
        ensure
          close_connection(conn) unless success
        end

        timeout_message = "Initial connection strategy timed out after #{@retry_timeout_sec}s. " \
                          "Substitution: #{substitution_strategy}, verification: #{role_to_verify}"
        # Keep the cause, which may say how to fix the configuration, when the last attempt failed to redirect.
        raise Errors::WriterRedirectFailedError, "#{timeout_message}. #{redirect_error.message}" if redirect_error

        raise Errors::AwsError, timeout_message
      end

      def resolve_candidate_host(original_host_info, url_type, substitution_strategy)
        return original_host_info if substitution_strategy == :none

        candidate = select_candidate_host(original_host_info, url_type, substitution_strategy)
        return candidate if candidate && instance_host?(candidate, original_host_info.host)

        # No instance URL available to substitute. This happens when topology hasn't been successfully queried yet.
        # Fall back to connecting via the initial endpoint.
        # Callers that want to wait for topology first opt in via INITIAL_CONNECTION_WAIT_FOR_TOPOLOGY_SEC (handled in #connect).
        logger.debug("Unable to resolve a substitute instance host for strategy '#{substitution_strategy}'; \
          connecting via the original endpoint '#{original_host_info&.host}'")
        original_host_info
      end

      # When INITIAL_CONNECTION_WAIT_FOR_TOPOLOGY_SEC is positive and only the initial (non-instance)
      # endpoint is known, block up to the timeout for the topology monitor to discover instance URLs
      # before making substitution/verification decisions. Limitation: force_refresh_host_list returns
      # the initial host list when the dialect is not final, so topology may still be unavailable after waiting.
      def wait_for_topology_if_configured(original_host)
        return unless @wait_for_topology_sec.positive?
        return unless only_initial_endpoint_known?(original_host)

        host_service.force_refresh_host_list?(timeout_sec: @wait_for_topology_sec)
      end

      # True when the topology contains a single host that is not an instance URL, i.e. we only have
      # the initial connection endpoint and the topology has not been queried yet.
      def only_initial_endpoint_known?(original_host)
        hosts = host_service.all_hosts
        hosts.size <= 1 && hosts.none? { |h| instance_host?(h, original_host) }
      end

      # Whether +host_info+ is a DB instance host that can be substituted for +original_host+. Instance hosts
      # are RDS instance endpoints, unless +original_host+ isn't a recognized RDS endpoint: they are then built
      # from the instance host pattern, which need not be an RDS host name, so any host other than a cluster
      # endpoint or +original_host+ itself counts.
      def instance_host?(host_info, original_host)
        host = host_info&.host.to_s
        return true if Utils::RdsUtils.rds_instance?(host)
        # If the original host is an RDS endpoint, only RDS instance endpoints are substituted for it, and the check
        # above already accepted those, so any other host is rejected. The looser checks below are only for an original
        # host the wrapper can't classify (e.g. CNAME or IP), whose instance hosts may not be built from a host pattern.
        return false if Utils::RdsUtils.identify_rds_type(original_host).rds?
        # Without a pattern that applies, the topology's instance hosts are bare instance identifiers.
        return false if instance_host_pattern_missing?

        !Utils::RdsUtils.identify_rds_type(host).rds? && !host.casecmp?(original_host.to_s)
      end

      # Whether the host list provider reports that its instance hosts can't be built because no instance host
      # pattern applies. Only known once the dialect has been resolved.
      def instance_host_pattern_missing?
        provider = host_service.host_list_provider
        provider.respond_to?(:instance_host_pattern_missing?) && provider.instance_host_pattern_missing?
      end

      # True once real topology has been discovered: more than one host, or a single instance URL.
      def topology_available?
        hosts = host_service.all_hosts
        return false if hosts.empty?

        hosts.size > 1 || Utils::RdsUtils.rds_instance?(hosts.first.host)
      end

      def open_connection_to(candidate_host, original_host_info, substitution_strategy, driver_props, pipeline_callable)
        if substitution_strategy == :none || candidate_host == original_host_info
          conn = pipeline_callable.call
          # Refresh topology in background when connecting via cluster endpoint
          host_service.force_refresh_host_list? if substitution_strategy != :none
          return conn
        end

        plugin_manager.connect(candidate_host, driver_props, true, plugin_to_skip: self)
      end

      # A writer cluster URL falls into one of these buckets, decided by the dialect first
      # (authoritative) and topology second (only to split active vs inactive within a global cluster):
      #   :single_region - dialect is final and not global -> connected to the writer's own cluster
      #   :global_active - global dialect, topology shows the writer is in this endpoint's region
      #   :global_inactive - global dialect, topology shows the writer is in another region
      #   :unresolved - dialect not final, or global but topology can't tell us which cluster this is
      def classify_writer_cluster(host)
        return :unresolved unless dialect_service.dialect_final?
        return :single_region unless dialect_service.db_dialect.global?

        # Global cluster: use the confirmed cross-region topology to locate the writer.
        return :unresolved unless topology_available?

        writer = find_writer_in_topology
        return :unresolved if writer.nil? || !Utils::RdsUtils.rds_instance?(writer.host)

        Utils::RdsUtils.same_region?(writer.host, host) ? :global_active : :global_inactive
      end

      def determine_substitution_strategy(url_type, classification)
        # @explicit_substitution was parsed at init; only the URL-dependent validity is checked here.
        if @explicit_substitution
          validate_substitution_strategy(@explicit_substitution, url_type)
          return @explicit_substitution
        end

        case url_type
        when Utils::RdsUrlType::RDS_GLOBAL_WRITER_CLUSTER
          :substitute_writer
        when Utils::RdsUrlType::RDS_WRITER_CLUSTER
          writer_cluster_substitution(classification)
        when Utils::RdsUrlType::RDS_READER_CLUSTER
          :substitute_reader
        else
          :none
        end
      end

      def determine_role_to_verify(url_type, classification, substitution_strategy)
        role = resolve_verify_role(url_type, classification, substitution_strategy)

        # :none is the explicit "skip verification" sentinel; normalize it to nil, which
        # connect_with_retry treats as "no role to verify".
        role == :none ? nil : role
      end

      # Whether +host_info+ is a host the wrapper can't classify, such as a custom domain or an IP address. It may
      # be a CNAME for a cluster endpoint whose DNS briefly points at the wrong instance after a failover, but the
      # wrapper can't tell which role the host is meant to reach, so it substitutes or verifies only when asked to.
      def unclassified_host?(host_info, url_type)
        host_info&.host_specified? == true && !url_type.rds?
      end

      # The role to verify on a host the wrapper can't classify, or nil to connect without verification. An explicit
      # INITIAL_CONNECTION_VERIFY_ROLE wins. Otherwise the role an explicit INITIAL_CONNECTION_SUBSTITUTE_HOST
      # substitutes is verified, as for cluster endpoints, since the substitute may have changed role since the
      # topology was read.
      #
      # @param explicit_role [Symbol, nil] the normalized role from #determine_role_to_verify
      # @param substitution_strategy [Symbol] the explicit substitution, or :none
      def unclassified_host_role_to_verify(explicit_role, substitution_strategy)
        return explicit_role if @explicit_verify_role

        case substitution_strategy
        when :substitute_writer then Host::HostRole::WRITER
        when :substitute_reader then Host::HostRole::READER
        end
      end

      # Instance hosts for a host the wrapper can't classify can only be built from an instance host pattern, so
      # substitution without one would connect to bare instance identifiers.
      #
      # @raise [Errors::AwsError] if no instance host pattern is set, or the one set doesn't apply to the cluster
      def validate_instance_host_pattern_set(host)
        return if @instance_host_pattern_set && !instance_host_pattern_missing?

        raise Errors::AwsError,
              "#{PropertyDefinition::INITIAL_CONNECTION_SUBSTITUTE_HOST.name} is set, but the connection host '#{host}' " \
              "is not a recognized RDS endpoint and #{PropertyDefinition::CLUSTER_INSTANCE_HOST_PATTERN.name} is not set, " \
              'so DB instance hosts cannot be built from the cluster topology. ' \
              "Set #{PropertyDefinition::CLUSTER_INSTANCE_HOST_PATTERN.name} to a DNS pattern that resolves to the " \
              "cluster's instances (for example, '?.XXX.us-east-1.rds.amazonaws.com'; for a Global Database, set " \
              "#{PropertyDefinition::GLOBAL_CLUSTER_INSTANCE_HOST_PATTERNS.name} instead), or unset " \
              "#{PropertyDefinition::INITIAL_CONNECTION_SUBSTITUTE_HOST.name}."
      end

      # On a cluster endpoint, the endpoint type rules out a verify role that contradicts the substitution. A host the
      # wrapper can't classify has no type, so a contradiction is rejected here: every attempt would substitute a
      # host with the wrong role and retry until the timeout.
      #
      # @raise [Errors::AwsError] if an explicit verify role contradicts the substituted role
      def validate_role_matches_substitution(role_to_verify, substitution_strategy)
        substituted_role = substitution_strategy == :substitute_writer ? Host::HostRole::WRITER : Host::HostRole::READER
        return if role_to_verify.nil? || role_to_verify == substituted_role

        raise Errors::AwsError,
              "#{PropertyDefinition::INITIAL_CONNECTION_VERIFY_ROLE.name}: '#{role_to_verify}' contradicts " \
              "#{PropertyDefinition::INITIAL_CONNECTION_SUBSTITUTE_HOST.name}: '#{substituted_role}'. " \
              "Set them to the same role, or set #{PropertyDefinition::INITIAL_CONNECTION_VERIFY_ROLE.name} to 'none'."
      end

      def resolve_verify_role(url_type, classification, substitution_strategy)
        # @explicit_verify_role was parsed at init; only the URL-dependent validity is checked here.
        if @explicit_verify_role
          validate_verify_role(@explicit_verify_role, url_type)
          return @explicit_verify_role
        end

        case url_type
        when Utils::RdsUrlType::RDS_GLOBAL_WRITER_CLUSTER
          Host::HostRole::WRITER
        when Utils::RdsUrlType::RDS_WRITER_CLUSTER
          writer_cluster_verification(classification, substitution_strategy)
        when Utils::RdsUrlType::RDS_READER_CLUSTER
          Host::HostRole::READER
        end
      end

      def writer_cluster_substitution(classification)
        case classification
        when :single_region, :global_active
          :substitute_writer
        when :global_inactive
          # INITIAL_CONNECTION_INACTIVE_SUBSTITUTE_HOST governs inactive cluster endpoints. When unset,
          # pass the endpoint through untouched. Users who want cross-region writer substitution must opt in explicitly.
          @inactive_substitution || :none
        else
          # :unresolved - we don't know enough to substitute safely; connect via the original endpoint.
          :none
        end
      end

      def writer_cluster_verification(classification, substitution_strategy)
        case classification
        when :single_region, :global_active
          Host::HostRole::WRITER
        when :global_inactive
          # INITIAL_CONNECTION_INACTIVE_VERIFY_ROLE takes priority when set. When unset, verify writer only if we substituted
          # a writer, which only happens when the user opted into substitution explicitly via INITIAL_CONNECTION_SUBSTITUTE_HOST
          # or INITIAL_CONNECTION_INACTIVE_SUBSTITUTE_HOST. Otherwise, do not verify role.
          if @inactive_verify_role
            @inactive_verify_role
          elsif substitution_strategy == :substitute_writer
            Host::HostRole::WRITER
          end
        end
        # :unresolved -> nil (no verification)
      end

      def select_candidate_host(original_host_info, url_type, substitution_strategy)
        return original_host_info if substitution_strategy == :none

        all_hosts = host_service.all_hosts
        return nil if all_hosts.empty?

        if substitution_strategy == :substitute_writer
          filtered = Utils::AccessibleRegions.filter_by_region(all_hosts, @accessible_regions)
          return filtered.find { |h| h.role == Host::HostRole::WRITER }
        end

        target_role = substitution_strategy == :substitute_reader ? Host::HostRole::READER : nil

        available_hosts = Utils::AccessibleRegions.filter_by_region(host_service.hosts, @accessible_regions)

        endpoint_region = url_type_has_region?(url_type) ? Utils::RdsUtils.rds_region(original_host_info.host) : nil
        if endpoint_region
          available_hosts = available_hosts.select do |h|
            Utils::RdsUtils.rds_region(h.host)&.casecmp(endpoint_region)&.zero?
          end
        end

        host_service.select_host(available_hosts, target_role, @host_selector_strategy)
      rescue StandardError => e
        logger.warn("Failed to select a host using the '#{@host_selector_strategy}' host selection strategy: #{e.message}")
        nil
      end

      def find_writer_in_topology
        host_service.all_hosts.find { |h| h.role == Host::HostRole::WRITER }
      end

      # Cluster-type endpoints are the only ones eligible for substitution/verification.
      def cluster_url?(url_type)
        [
          Utils::RdsUrlType::RDS_GLOBAL_WRITER_CLUSTER,
          Utils::RdsUrlType::RDS_WRITER_CLUSTER,
          Utils::RdsUrlType::RDS_READER_CLUSTER,
          Utils::RdsUrlType::RDS_CUSTOM_CLUSTER
        ].include?(url_type)
      end

      # Parse the substitution/verification props up front so a malformed value  fails fast at wrapper construction.
      # URL-dependent validity (e.g. 'writer' on a reader cluster) will checked in #connect.
      # An unset prop parses to nil, an explicit 'none' parses to :none.
      def parse_role_props(props)
        raw_substitution = PropertyDefinition::INITIAL_CONNECTION_SUBSTITUTE_HOST.get(props)
        @explicit_substitution = raw_substitution && parse_substitution_value(raw_substitution)

        raw_verify_role = PropertyDefinition::INITIAL_CONNECTION_VERIFY_ROLE.get(props)
        @explicit_verify_role = raw_verify_role && parse_verify_role_value(raw_verify_role)

        raw_inactive_substitution = PropertyDefinition::INITIAL_CONNECTION_INACTIVE_SUBSTITUTE_HOST.get(props)
        @inactive_substitution = raw_inactive_substitution && parse_inactive_substitution_value(raw_inactive_substitution)

        raw_inactive_verify_role = PropertyDefinition::INITIAL_CONNECTION_INACTIVE_VERIFY_ROLE.get(props)
        @inactive_verify_role = raw_inactive_verify_role && parse_inactive_verify_role_value(raw_inactive_verify_role)
      end

      def parse_inactive_substitution_value(value)
        strategy = parse_substitution_value(value)
        return strategy if %i[substitute_writer none].include?(strategy)

        raise Errors::AwsError,
              "#{PropertyDefinition::INITIAL_CONNECTION_INACTIVE_SUBSTITUTE_HOST.name}: '#{value}' is not valid. " \
              "Valid values are 'writer' or 'none'."
      end

      def parse_inactive_verify_role_value(value)
        role = parse_verify_role_value(value)
        return role if [Host::HostRole::WRITER, :none].include?(role)

        raise Errors::AwsError,
              "#{PropertyDefinition::INITIAL_CONNECTION_INACTIVE_VERIFY_ROLE.name}: '#{value}' is not valid. " \
              "Valid values are 'writer' or 'none'."
      end

      def parse_substitution_value(value)
        normalized = value.to_s.downcase
        strategy = SUBSTITUTION_STRATEGIES[normalized]
        unless strategy
          raise Errors::AwsError,
                "Invalid #{PropertyDefinition::INITIAL_CONNECTION_SUBSTITUTE_HOST.name} value: '#{value}'. " \
                "Valid values: #{SUBSTITUTION_STRATEGIES.keys.join(', ')}"
        end
        strategy
      end

      def parse_verify_role_value(value)
        normalized = value.to_s.downcase
        unless VERIFY_ROLES.key?(normalized)
          raise Errors::AwsError,
                "Invalid #{PropertyDefinition::INITIAL_CONNECTION_VERIFY_ROLE.name} value: '#{value}'. " \
                "Valid values: #{VERIFY_ROLES.keys.join(', ')}"
        end
        VERIFY_ROLES[normalized]
      end

      def validate_substitution_strategy(strategy, url_type)
        return if strategy == :none

        if url_type == Utils::RdsUrlType::RDS_INSTANCE
          raise Errors::AwsError,
                "#{PropertyDefinition::INITIAL_CONNECTION_SUBSTITUTE_HOST.name} cannot be set when connecting to an instance endpoint"
        end

        if strategy == :substitute_writer &&
           [Utils::RdsUrlType::RDS_READER_CLUSTER, Utils::RdsUrlType::RDS_CUSTOM_CLUSTER].include?(url_type)
          raise Errors::AwsError,
                "#{PropertyDefinition::INITIAL_CONNECTION_SUBSTITUTE_HOST.name}: 'writer' is invalid for reader or custom cluster endpoints"
        end

        if strategy == :substitute_reader &&
           [Utils::RdsUrlType::RDS_WRITER_CLUSTER, Utils::RdsUrlType::RDS_GLOBAL_WRITER_CLUSTER].include?(url_type)
          raise Errors::AwsError,
                "#{PropertyDefinition::INITIAL_CONNECTION_SUBSTITUTE_HOST.name}: 'reader' is invalid for writer or global cluster endpoints"
        end

        return unless strategy == :substitute_any && url_type != Utils::RdsUrlType::RDS_CUSTOM_CLUSTER

        raise Errors::AwsError,
              "#{PropertyDefinition::INITIAL_CONNECTION_SUBSTITUTE_HOST.name}: 'any' is only valid for custom cluster endpoints"
      end

      def validate_verify_role(role, url_type)
        return if role.nil? || role == :none

        if role == Host::HostRole::READER &&
           [Utils::RdsUrlType::RDS_WRITER_CLUSTER, Utils::RdsUrlType::RDS_GLOBAL_WRITER_CLUSTER].include?(url_type)
          raise Errors::AwsError,
                "#{PropertyDefinition::INITIAL_CONNECTION_VERIFY_ROLE.name}: 'reader' is invalid for writer or global cluster endpoints"
        end

        # A custom endpoint can only be of type 'reader' or 'any', so writer verification is not allowed.
        return unless role == Host::HostRole::WRITER &&
                      [Utils::RdsUrlType::RDS_READER_CLUSTER, Utils::RdsUrlType::RDS_CUSTOM_CLUSTER].include?(url_type)

        raise Errors::AwsError,
              "#{PropertyDefinition::INITIAL_CONNECTION_VERIFY_ROLE.name}: 'writer' is invalid for reader or custom cluster endpoints"
      end

      def readers_in_topology?(hosts)
        return false if hosts.nil? || hosts.empty?

        hosts.any? { |h| h.role == Host::HostRole::READER }
      end

      def url_type_has_region?(url_type)
        [
          Utils::RdsUrlType::RDS_WRITER_CLUSTER,
          Utils::RdsUrlType::RDS_READER_CLUSTER,
          Utils::RdsUrlType::RDS_CUSTOM_CLUSTER,
          Utils::RdsUrlType::RDS_INSTANCE,
          Utils::RdsUrlType::RDS_PROXY,
          Utils::RdsUrlType::RDS_PROXY_ENDPOINT
        ].include?(url_type)
      end

      def close_connection(conn)
        return if conn.nil?

        dialect_service.driver_dialect.close_connection(conn)
      rescue StandardError
        # Ignore errors when closing a connection during cleanup
      end

      def monotonic_time
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def host_service
        @service_container.host_service
      end

      def dialect_service
        @service_container.dialect_service
      end

      def plugin_manager
        @service_container.plugin_manager
      end
    end
  end
end
