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
require_relative '../host/host_info'
require_relative '../host/host_role'
require_relative '../host/host_availability'
require_relative '../logging'
require_relative '../services/host_service'
require_relative '../utils/rds_utils'
require_relative '../utils/rds_url_type'
require_relative '../utils/retry_util'
require_relative '../utils/telemetry/telemetry_const'
require_relative '../wrapper_property'
require_relative 'failover_mode'

module AwsAdvancedRubyDriverWrapper
  module Plugins
    class FailoverPlugin
      include Logging

      ReaderFailoverResult = Data.define(:connection, :host_info)
      FailoverCounters = Data.define(:triggered, :succeeded, :failed)

      SUCCESSFUL_FAILOVER_ERRORS = [Errors::FailoverSuccessError, Errors::TransactionStateUnknownError].freeze

      TELEMETRY_WRITER_FAILOVER = 'failover to writer host'
      TELEMETRY_READER_FAILOVER = 'failover to replica'

      PLUGIN_CODE = 'failover'

      # Connection hosts already warned about a missing cluster_instance_host_pattern, so that the warning is
      # logged once per host rather than once per connection.
      MISSING_PATTERN_WARNED_HOSTS = Concurrent::Set.new

      def initialize(service_container, props = ::Concurrent::Map.new)
        @service_container = service_container
        @wrapper_props = props
        @telemetry_factory = service_container.telemetry_factory
        @telemetry_failover_additional_top_trace = PropertyDefinition::TELEMETRY_FAILOVER_ADDITIONAL_TOP_TRACE.get_bool(props)
        @writer_failover_counters = failover_counters('writer_failover')
        @reader_failover_counters = failover_counters('reader_failover')

        @retry_util = Utils::RetryUtil.new(service_container)
        @failover_timeout = PropertyDefinition::FAILOVER_TIMEOUT_SEC.get_float(props)
        @reader_selector_strategy = PropertyDefinition::FAILOVER_READER_HOST_SELECTOR_STRATEGY.get(props)
        Services::HostService.validate_strategy!(@reader_selector_strategy, props)
        @failover_mode = nil
        @rds_url_type = nil
        @closed_explicitly = false

        network_methods = @service_container.dialect_service.driver_dialect.network_bound_methods
        @subscribed_methods = (Set['connect'] | network_methods).freeze
      end

      attr_reader :subscribed_methods

      def connect(host_info, driver_props, is_initial_connection, pipeline_callable)
        init_failover_mode
        conn = connect_with_failover(host_info, driver_props, is_initial_connection, pipeline_callable)
        warn_if_instance_host_pattern_missing if is_initial_connection
        conn
      end

      def execute(method_name, pipeline_callable, *, **, &)
        if can_direct_execute?(method_name)
          @closed_explicitly = true if method_name == RubyMethod::CONNECTION_CLOSE.name
          return pipeline_callable.call
        end

        conn = connection_service.current_connection
        if conn.nil?
          logger.warn do
            "[execute] current_connection is nil for #{method_name} — " \
              "host_info=#{connection_service.current_host_info&.host}, " \
              "closed_explicitly=#{@closed_explicitly}, failover_mode=#{@failover_mode.inspect}"
          end
        elsif !@closed_explicitly && driver_dialect.closed?(conn)
          logger.warn("#{method_name} was called on closed connection #{conn} to #{connection_service.current_host_info}. " \
                      'The driver will attempt to failover and then execute.')
          failover
        end

        begin
          pipeline_callable.call
        rescue StandardError => e
          handle_error(e)
        end
      end

      private

      def connect_with_failover(host_info, driver_props, is_initial_connection, pipeline_callable)
        unless PropertyDefinition::ENABLE_CONNECT_FAILOVER.get_bool(@wrapper_props)
          return verified_connection(is_initial_connection, host_info, driver_props, pipeline_callable)
        end

        topology_host = host_service.hosts.find { |h| h.host_and_port == host_info&.host_and_port }

        if !topology_host.nil? && topology_host.availability == Host::HostAvailability::UNAVAILABLE
          host_service.refresh_host_list
          return connect_via_failover(is_initial_connection)
        end

        begin
          conn = verified_connection(is_initial_connection, host_info, driver_props, pipeline_callable)
          host_service.refresh_host_list if is_initial_connection
          conn
        rescue StandardError => e
          raise unless trigger_failover?(e)

          host_service.set_availability(host_info, Host::HostAvailability::UNAVAILABLE)
          connect_via_failover(is_initial_connection)
        end
      end

      # Failover needs DB instance hosts it can resolve. Whether it has them is only known once the initial
      # connection has settled the dialect: cluster dialects (Aurora, RDS Multi-AZ DB cluster) then use an
      # RdsHostListProvider, which reports whether the instance host pattern is missing. A single instance or a
      # community database never has one, so it isn't affected. A missing pattern is logged as a warning, once
      # per host, and the connection is still returned; failover then fails immediately (see
      # #raise_if_instance_host_pattern_missing).
      def warn_if_instance_host_pattern_missing
        return unless instance_host_pattern_missing?

        host = connection_service.initial_host_info&.host
        return unless MISSING_PATTERN_WARNED_HOSTS.add?(host)

        logger.warn("#{missing_instance_host_pattern_problem(host)}. Failover will fail with FailoverFailedError. " \
                    "#{missing_instance_host_pattern_fix}")
      end

      # Failover can't reach any DB instance when the instance host pattern is missing, since the instance hosts
      # are bare instance identifiers. Failing right away, with the same explanation as the warning logged at
      # connect, is better than retrying them until failover_timeout_sec.
      #
      # @raise [Errors::FailoverFailedError] if the instance host pattern is missing
      def raise_if_instance_host_pattern_missing
        return unless instance_host_pattern_missing?

        host = connection_service.initial_host_info&.host
        raise Errors::FailoverFailedError,
              "Failover is not possible. #{missing_instance_host_pattern_problem(host)}. #{missing_instance_host_pattern_fix}"
      end

      def instance_host_pattern_missing?
        provider = host_service.host_list_provider
        provider.respond_to?(:instance_host_pattern_missing?) && provider.instance_host_pattern_missing?
      end

      # @return [Boolean] whether wrapper_plugins was set by the user. This plugin is loaded, so it is in the list.
      def plugin_requested_explicitly?
        @wrapper_props.key?(PropertyDefinition::PLUGINS.name)
      end

      # The warning logged at connect and the error raised by failover are both built from the methods below, so
      # they describe the problem and its fix the same way.

      # @return [String] a clause, without trailing punctuation, saying why the instance hosts can't be built
      def missing_instance_host_pattern_reason(host)
        "The connection host '#{host}' is not a recognized RDS endpoint and " \
          "#{PropertyDefinition::CLUSTER_INSTANCE_HOST_PATTERN.name} is not set"
      end

      # @return [String] what to set cluster_instance_host_pattern to, phrased to follow "Set" or "set"
      def instance_host_pattern_setting
        "#{PropertyDefinition::CLUSTER_INSTANCE_HOST_PATTERN.name} to a DNS pattern that resolves to the cluster's " \
          "instances (for example, '?.XXX.us-east-1.rds.amazonaws.com', or '?' if bare instance identifiers " \
          'resolve in your environment)'
      end

      # @return [String] a clause, without trailing punctuation, describing the problem
      def missing_instance_host_pattern_problem(host)
        "#{missing_instance_host_pattern_reason(host)}, so the #{self.class::PLUGIN_CODE} plugin cannot build " \
          'DB instance hosts from the cluster topology'
      end

      # @return [String] the fixes, as one or more full sentences
      def missing_instance_host_pattern_fix
        plugin_code = self.class::PLUGIN_CODE
        remedy = if plugin_requested_explicitly?
                   "remove #{plugin_code} from #{PropertyDefinition::PLUGINS.name}"
                 else
                   "set #{PropertyDefinition::PLUGINS.name} to a list without #{plugin_code} (it is enabled by default)"
                 end

        "Set #{instance_host_pattern_setting}, or #{remedy}."
      end

      def connect_via_failover(is_initial_connection)
        begin
          failover
        rescue Errors::FailoverSuccessError => _e
          conn = connection_service.current_connection
        end

        host_service.refresh_host_list if is_initial_connection
        conn
      end

      def connection_service
        @service_container.connection_service
      end

      def host_service
        @service_container.host_service
      end

      def dialect_service
        @service_container.dialect_service
      end

      def driver_dialect
        dialect_service.driver_dialect
      end

      def db_dialect
        dialect_service.db_dialect
      end

      def init_failover_mode
        return unless @rds_url_type.nil?

        @failover_mode = FailoverMode.from_value(PropertyDefinition::FAILOVER_MODE.get(@wrapper_props))
        # Only an explicit strict_writer asks for writer verification on hosts the wrapper can't classify.
        # The inferred mode below is strict_writer for every such host, even one that points at a reader.
        @explicit_strict_writer = @failover_mode == FailoverMode::STRICT_WRITER
        initial_host = connection_service.initial_host_info

        @rds_url_type = Utils::RdsUtils.identify_rds_type(initial_host&.host)
        reject_rds_proxy_endpoint

        if @failover_mode.nil?
          @failover_mode = if @rds_url_type == Utils::RdsUrlType::RDS_READER_CLUSTER
                             FailoverMode::READER_OR_WRITER
                           else
                             FailoverMode::STRICT_WRITER
                           end
        end

        logger.debug { "failover_mode=#{@failover_mode}" }
      end

      # RDS Proxy handles failover internally, so a failover plugin must not be layered on top of it.
      #
      # @raise [Errors::AwsError] if the initial endpoint is an RDS Proxy endpoint
      def reject_rds_proxy_endpoint
        return unless [Utils::RdsUrlType::RDS_PROXY, Utils::RdsUrlType::RDS_PROXY_ENDPOINT].include?(@rds_url_type)

        raise Errors::AwsError,
              'The failover plugin is not compatible with RDS Proxy endpoints. ' \
              'RDS Proxy handles failover internally - please remove the failover plugin from your configuration.'
      end

      def can_direct_execute?(method_name)
        method_name == RubyMethod::CONNECTION_CLOSE.name ||
          method_name == RubyMethod::CONNECTION_PING.name
      end

      def handle_error(error)
        logger.debug { "Detected error: #{error.message}" }
        raise error unless trigger_failover?(error)

        invalidate_current_connection
        host_service.set_availability(
          connection_service.current_host_info,
          Host::HostAvailability::UNAVAILABLE
        )

        failover
        # Failover will be skipped if the connection was explicitly closed. In this case we raise the error here.
        raise error
      end

      def trigger_failover?(error)
        if host_service.all_hosts.empty?
          logger.debug do
            "Skipping failover for #{connection_service.current_host_info}: no topology available."
          end
          return false
        end

        return true if dialect_service.network_error?(error)

        dialect_service.read_only_error?(error) && failover_on_read_only_error?
      end

      # Whether a read-only error should trigger failover. It should only do so when failover would
      # target a writer, since a read-only error means the current connection is not one.
      #
      # @return [Boolean]
      def failover_on_read_only_error?
        @failover_mode == FailoverMode::STRICT_WRITER
      end

      # Rolls back an open transaction on the current connection so it does not linger server-side.
      #
      # The broken connection is intentionally left open rather than closed here. A real pg/mysql2
      # connection is left broken-but-open on network failure; its owner (ActiveRecord via
      # disconnect!/discard!, or a raw-driver caller) is responsible for closing it. Closing it eagerly
      # mid-error-handling would leave the facade pointing at a freed object on a failed failover, so
      # introspection calls AR makes during its error path (e.g. transaction_status, ping) would raise
      # instead of reporting a broken state. On a successful failover the old connection is closed when
      # the new one is swapped in via ConnectionService#update_current_connection.
      def invalidate_current_connection
        conn = connection_service.current_connection
        return if conn.nil?
        return unless @service_container.session_state_service.in_transaction?

        begin
          # The application owns this connection: bound the wait, but leave it open if the ROLLBACK times out.
          dialect_service.with_query_timeout(conn, close_on_timeout: false) do
            driver_dialect.execute(conn, 'ROLLBACK')
          end
        rescue StandardError
          nil
        end
      end

      def failover
        if @closed_explicitly
          logger.debug { 'Connection was explicitly closed, skipping failover' }
          return
        end

        if @failover_mode == FailoverMode::STRICT_WRITER
          with_failover_telemetry(TELEMETRY_WRITER_FAILOVER) { count_failover(@writer_failover_counters) { failover_writer } }
        else
          with_failover_telemetry(TELEMETRY_READER_FAILOVER) { count_failover(@reader_failover_counters) { failover_reader } }
        end
      end

      def failover_counters(prefix)
        FailoverCounters.new(
          triggered: @telemetry_factory.create_counter("#{prefix}.triggered.count"),
          succeeded: @telemetry_factory.create_counter("#{prefix}.completed.success.count"),
          failed: @telemetry_factory.create_counter("#{prefix}.completed.failed.count")
        )
      end

      # Records a failover as a span. Failover always ends in an error: a successful one ends in one
      # of SUCCESSFUL_FAILOVER_ERRORS, which marks the span as succeeded, and any other error marks it
      # as failed. With telemetry_failover_additional_top_trace enabled, the span is also submitted as
      # a trace of its own.
      def with_failover_telemetry(span_name)
        telemetry_context = nil
        @telemetry_factory.in_context(span_name, Utils::Telemetry::TraceLevel::NESTED) do |context|
          telemetry_context = context
          yield
        rescue *SUCCESSFUL_FAILOVER_ERRORS => e
          context.success = true
          context.record_exception(e)
          raise
        rescue StandardError => e
          context.success = false
          context.record_exception(e)
          raise
        end
      ensure
        submit_failover_copy(telemetry_context) if telemetry_context && @telemetry_failover_additional_top_trace
      end

      # Runs while the failover's outcome is propagating, so an error here must not replace it.
      def submit_failover_copy(telemetry_context)
        @telemetry_factory.post_copy(telemetry_context, Utils::Telemetry::TraceLevel::FORCE_TOP_LEVEL)
      rescue StandardError => e
        logger.debug { "Unable to submit the failover trace as a trace of its own: #{e.message}" }
      end

      # Counts a failover as triggered, and then as succeeded or failed according to how it ends.
      def count_failover(counters)
        counters.triggered.inc
        begin
          yield
        rescue *SUCCESSFUL_FAILOVER_ERRORS
          counters.succeeded.inc
          raise
        rescue StandardError
          counters.failed.inc
          raise
        end
      end

      def failover_reader
        failover_start = Time.now
        failover_deadline = failover_start + @failover_timeout

        logger.info { 'Starting reader failover' }
        raise_if_instance_host_pattern_missing

        unless host_service.force_refresh_host_list?(verify_writer: false, timeout_sec: 0)
          raise Errors::FailoverFailedError, 'The request to discover the new topology was unsuccessful'
        end

        begin
          was_in_transaction = @service_container.session_state_service.in_transaction?
          result = reader_failover_connection(failover_deadline)
          raise Errors::FailoverFailedError, 'Unable to connect to a reader instance' unless result&.connection

          connection_service.update_current_connection(result.connection, result.host_info)
        rescue Timeout::Error
          raise Errors::FailoverFailedError, 'Unable to connect to a reader instance'
        end

        raise_failover_success_error(was_in_transaction)
      ensure
        duration_ms = ((Time.now - failover_start) * 1000).round
        logger.debug { "Reader failover duration: #{duration_ms}ms" }
      end

      def failover_writer
        failover_start = Time.now
        failover_deadline = failover_start + @failover_timeout
        result = nil

        logger.info { 'Starting writer failover' }
        raise_if_instance_host_pattern_missing

        begin
          unless host_service.force_refresh_host_list?(verify_writer: true, timeout_sec: @failover_timeout)
            raise Errors::FailoverFailedError, 'The request to discover the new topology timed out or was unsuccessful'
          end

          was_in_transaction = @service_container.session_state_service.in_transaction?
          result = @retry_util.connect_to_writer(self, @service_container.plugin_manager, deadline: failover_deadline)
          raise Errors::FailoverFailedError, 'Unable to connect to a writer instance' unless result&.connection && result.host_info

          connection_service.update_current_connection(result.connection, result.host_info)
        rescue Timeout::Error
          close_quietly(result&.connection)
          raise Errors::FailoverFailedError,
                "Writer failover timed out after #{@failover_timeout}s. Unable to connect to a new writer instance."
        ensure
          duration_ms = ((Time.now - failover_start) * 1000).round
          logger.debug { "Writer failover duration: #{duration_ms}ms" }
        end

        raise_failover_success_error(was_in_transaction)
      end

      def raise_failover_success_error(was_in_transaction)
        logger.debug { "Established connection to: #{connection_service.current_host_info}" }
        raise Errors::FailoverSuccessError unless was_in_transaction

        @service_container.session_state_service.in_transaction = false
        raise Errors::TransactionStateUnknownError
      end

      def reader_failover_connection(deadline)
        original_writer = nil
        original_writer_still_writer = false

        loop do
          break if Time.now >= deadline

          hosts = host_service.hosts
          reader_candidates = hosts.select { |h| h.role == Host::HostRole::READER }
          original_writer ||= hosts.find { |h| h.role == Host::HostRole::WRITER }

          result = try_reader_candidates(reader_candidates, deadline)
          return result if result

          result = try_original_writer(original_writer, original_writer_still_writer)
          case result
          when ReaderFailoverResult
            return result
          when :still_writer
            original_writer_still_writer = true
          end

          sleep(0.1)
        end

        raise Timeout::Error, 'The reader failover process was not able to establish a connection before timing out.'
      end

      def try_reader_candidates(reader_candidates, deadline)
        remaining = reader_candidates.dup

        while !remaining.empty? && Time.now < deadline
          candidate = select_reader_candidate(remaining)
          if candidate.nil?
            # Unable to find available candidate in the host list. Let's try assuming all hosts are available.
            available = remaining.map do |h|
              h.deep_dup.tap { |dup| dup.availability = Host::HostAvailability::AVAILABLE }
            end
            candidate = select_reader_candidate(available)
          end

          if candidate.nil?
            logger.debug { 'Unable to find reader in the updated host list.' }
            break
          end

          outcome, result = attempt_reader_connection(candidate)
          case outcome
          when :success
            return result
          when :writer
            reader_candidates.delete(candidate)
            remaining.delete(candidate)
          else
            remaining.delete(candidate)
          end
        end

        nil
      end

      def try_original_writer(original_writer, original_writer_still_writer)
        return nil if original_writer.nil?
        return nil if @failover_mode == FailoverMode::STRICT_READER && original_writer_still_writer

        outcome, result = attempt_reader_connection(original_writer)
        case outcome
        when :success
          result
        when :writer
          :still_writer
        else
          logger.debug { "Failed to connect to host: #{original_writer.url}" }
          nil
        end
      end

      def attempt_reader_connection(host_info)
        conn = @service_container.plugin_manager.connect(host_info, connection_service.driver_props, false, plugin_to_skip: self)
        # Since the roles in the host list might not be accurate, we execute a query to check the instance's role.
        # A candidate connection the wrapper opened and has not handed out, so it may be closed on timeout.
        role = dialect_service.with_query_timeout(conn, close_on_timeout: true) { db_dialect.host_role(conn) }

        if role == Host::HostRole::READER || @failover_mode != FailoverMode::STRICT_READER
          updated_host = host_info.deep_dup(role: role)
          return [:success, ReaderFailoverResult.new(conn, updated_host)]
        end

        # The role is WRITER or UNKNOWN, and we are in STRICT_READER mode, so the connection is not valid.
        close_quietly(conn)
        if role == Host::HostRole::WRITER
          [:writer, nil]
        else
          logger.debug do
            "Unable to determine host role for #{host_info.url}. " \
              'Since failover mode is set to STRICT_READER and the host may be a writer, ' \
              'it will not be selected for reader failover.'
          end
          [:unknown, nil]
        end
      rescue StandardError
        close_quietly(conn)
        [:failed, nil]
      end

      def select_reader_candidate(hosts)
        host_service.select_host(
          hosts,
          Host::HostRole::READER,
          @reader_selector_strategy
        )
      rescue StandardError => e
        logger.warn("Failed to select a reader using the '#{@reader_selector_strategy}' host selection strategy: #{e.message}")
        nil
      end

      def verified_connection(is_initial_connection, host_info, driver_props, connect_func)
        # No verification needed - continue with the regular workflow.
        return connect_func.call unless verify_writer_role?(host_info)

        conn = connect_func.call
        # Not handed to the application yet, so the wrapper may close it on timeout.
        role = dialect_service.with_query_timeout(conn, close_on_timeout: true) { db_dialect.host_role(conn) }
        if role == Host::HostRole::WRITER
          host_service.refresh_host_list
          return conn
        end

        # The host reached a reader. We will try to redirect to the writer instance.
        host_service.force_refresh_host_list?(verify_writer: false, timeout_sec: 5.0)
        writer = redirect_target(conn, host_info)

        # For a DNS name, its DNS likely still points at the old writer. Connect to the writer instance instead.
        logger.debug { "#{host_info.host} reached a reader. Opening a connection to the writer instance #{writer.host}" }
        begin
          writer_conn = @service_container.plugin_manager.connect(writer, driver_props, false, plugin_to_skip: self)
        rescue StandardError
          close_quietly(conn)
          raise
        end
        connection_service.initial_host_info = writer if is_initial_connection

        # Close the incorrect reader connection.
        close_quietly(conn)
        writer_conn
      end

      # The writer instance to redirect a reader connection +conn+, opened to +host_info+, to. Closes +conn+ and
      # raises when there is none.
      #
      # @raise [Errors::WriterRedirectFailedError] if the topology has no writer instance the wrapper can connect to
      # @raise [Errors::AwsError] if the writer is not in the allowed hosts
      def redirect_target(conn, host_info)
        failed = "A writer was required, but #{host_info.host} reached a reader, and the connection could not be " \
                 'redirected to the writer instance'
        if instance_host_pattern_missing?
          # The topology's instance hosts are bare instance identifiers, which can't be connected to.
          close_quietly(conn)
          raise Errors::WriterRedirectFailedError,
                "#{failed}. #{missing_instance_host_pattern_problem(host_info.host)}. #{missing_instance_host_pattern_fix}"
        end

        writer = host_service.all_hosts.find { |h| h.role == Host::HostRole::WRITER }
        if writer.nil? || Utils::RdsUtils.rds_cluster_dns?(writer.host) || same_host?(writer, host_info)
          # The topology has no writer instance, typically because it only lists the connection host itself: it is
          # not known yet, or the database is not a cluster the wrapper can query the topology of.
          close_quietly(conn)
          raise Errors::WriterRedirectFailedError, "#{failed}: no writer instance is known from the topology."
        end

        unless host_service.hosts.any? { |h| h.host_and_port == writer.host_and_port }
          close_quietly(conn)
          raise Errors::AwsError, "Current writer #{writer.host_and_port} is not in allowed hosts"
        end

        writer
      end

      # Whether a new connection to +host_info+ must be checked for the writer role. A writer cluster endpoint or
      # a Global Database writer endpoint is always checked, since its DNS can briefly point at the old writer after
      # a failover or switchover. A host the wrapper can't classify, such as a custom domain or an IP address, may
      # be a CNAME for a writer cluster endpoint, so it is checked only when the application explicitly set
      # failover_mode to strict_writer. Other RDS endpoints are not checked: they either aren't meant to reach the
      # writer, point at a fixed instance, or route statements through routers or to member clusters rather than to
      # instances in the topology, so there is nothing to redirect to.
      def verify_writer_role?(host_info)
        url_type = Utils::RdsUtils.identify_rds_type(host_info&.host)
        return true if [Utils::RdsUrlType::RDS_WRITER_CLUSTER, Utils::RdsUrlType::RDS_GLOBAL_WRITER_CLUSTER].include?(url_type)

        @explicit_strict_writer == true && host_info&.host_specified? == true && !url_type.rds?
      end

      def same_host?(host_a, host_b)
        host_a.host.to_s.casecmp?(host_b&.host.to_s)
      end

      def close_quietly(conn)
        return if conn.nil?

        driver_dialect.close_connection(conn)
      rescue StandardError
        # ignore
      end
    end
  end
end
