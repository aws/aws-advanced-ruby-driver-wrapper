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

require 'aws-sdk-rds'
require 'resolv'
require_relative 'database_engine'
require_relative 'database_engine_deployment'
require_relative 'driver_helper'
require_relative 'proxy_helper'
require_relative 'test_driver'
require_relative 'test_environment'
require_relative 'test_instance_info'

module Integration
  class RdsTestUtility
    TRUE_VALUES = [true, 1, '1', 'true', 't', 'TRUE', 'T'].freeze

    # An example that triggers a real cluster failover leaves the demoted instance rebooting, and Aurora reports
    # the cluster as 'available' again long before that instance accepts connections. Recovery has been observed
    # to take around 9 minutes, so give it more room than the RDS failover window suggests.
    DEFAULT_INSTANCES_UP_TIMEOUT_SECS = 600

    # simulate_temporary_failure re-enables connectivity from a background thread once the failure window
    # closes, which can be after the example that started it has finished. Those threads are tracked here so
    # that test preparation can wait for them, rather than letting a stale re-enable land in the middle of a
    # later example.
    @pending_failures = []
    @pending_failures_mutex = Mutex.new

    def self.await_pending_failures(timeout_secs: 60)
      pending = @pending_failures_mutex.synchronize do
        @pending_failures.dup.tap { @pending_failures.clear }
      end
      pending.each { |thread| thread.join(timeout_secs) }
    end

    def self.track_pending_failure(thread)
      @pending_failures_mutex.synchronize { @pending_failures << thread }
    end

    def initialize(region, endpoint: nil)
      @region = region
      @endpoint = endpoint
      options = { region: region }
      options[:endpoint] = endpoint if endpoint
      @client = Aws::RDS::Client.new(**options)
    end

    attr_reader :region

    def self.utility
      env = TestEnvironment.current
      new(env.aurora_region, endpoint: env.rds_endpoint)
    end

    # A utility bound to the GDB secondary region. Global cluster APIs run against the primary region,
    # but describing/classifying secondary-region instances requires a secondary-region client.
    def self.secondary_utility
      env = TestEnvironment.current
      raise 'No secondary region configured for this environment' if env.secondary_region.nil?

      new(env.secondary_region, endpoint: env.rds_endpoint)
    end

    def db_instance(instance_id)
      @client.describe_db_instances(db_instance_identifier: instance_id).db_instances.first
    rescue Aws::RDS::Errors::DBInstanceNotFound
      nil
    end

    def db_instance_exist?(instance_id)
      !db_instance(instance_id).nil?
    end

    def create_db_instance(instance_id)
      env = TestEnvironment.current
      deployment = env.deployment
      raise "create_db_instance not supported for deployment: #{deployment}" unless deployment == DatabaseEngineDeployment::AURORA

      delete_db_instance(instance_id) if db_instance_exist?(instance_id)

      @client.create_db_instance(
        db_cluster_identifier: env.cluster_name,
        db_instance_identifier: instance_id,
        db_instance_class: 'db.r5.large',
        engine: self.class.aurora_engine_name(env.engine),
        publicly_accessible: true
      )

      instance = wait_until_instance_has_desired_status(instance_id, 15, 'available')
      raise "CreateDBInstanceFailed: #{instance_id}" if instance.nil?

      TestInstanceInfo.new('instanceId' => instance.db_instance_identifier,
                           'host' => instance.endpoint&.address,
                           'port' => instance.endpoint&.port)
    end

    def delete_db_instance(instance_id)
      @client.delete_db_instance(db_instance_identifier: instance_id, skip_final_snapshot: true)
      wait_until_instance_has_desired_status(instance_id, 15, 'deleted')
    end

    def wait_until_instance_has_desired_status(instance_id, wait_time_mins, desired_status)
      stop_time = Time.now + (wait_time_mins * 60)
      loop do
        raise "Timeout waiting for instance #{instance_id} to reach status '#{desired_status}'" if Time.now > stop_time

        instance = db_instance(instance_id)
        return instance if instance&.db_instance_status == desired_status
        return nil if instance.nil? && desired_status == 'deleted'

        sleep(1)
      end
    end

    def wait_until_cluster_has_desired_status(cluster_id, desired_status)
      stop_time = Time.now + 600
      loop do
        raise "Timeout: cluster #{cluster_id} did not reach '#{desired_status}'" if Time.now > stop_time

        cluster = db_cluster(cluster_id)
        return nil if cluster.nil? && desired_status == 'deleted'
        return if cluster&.status == desired_status

        sleep(10)
      end
    end

    def db_cluster(cluster_id)
      @client.describe_db_clusters(db_cluster_identifier: cluster_id).db_clusters.first
    rescue Aws::RDS::Errors::DBClusterNotFoundFault
      nil
    end

    def db_instance_writer?(instance_id, cluster_id: nil)
      cluster_id ||= TestEnvironment.current.cluster_name
      cluster = db_cluster(cluster_id)
      raise "ClusterNotFound: #{cluster_id}" if cluster.nil?

      member = cluster.db_cluster_members.find { |m| m.db_instance_identifier == instance_id }
      raise "ClusterMemberNotFound: #{instance_id}" if member.nil?

      member.is_cluster_writer
    end

    def cluster_writer_instance_id(cluster_id = nil)
      cluster_id ||= TestEnvironment.current.cluster_name
      cluster = db_cluster(cluster_id)
      raise "ClusterNotFound: #{cluster_id}" if cluster.nil?

      writer = cluster.db_cluster_members.find(&:is_cluster_writer)
      raise "WriterInstanceNotFound: #{cluster_id}" if writer.nil?

      writer.db_instance_identifier
    end

    # Live reader instance ids for a cluster (every member that is not the writer), from RDS describe.
    # Use this instead of a statically-ordered instance list: roles drift after any failover, so the
    # instance that was a reader at env-build time may now be the writer and vice versa.
    def cluster_reader_instance_ids(cluster_id = nil)
      cluster_id ||= TestEnvironment.current.cluster_name
      cluster = db_cluster(cluster_id)
      raise "ClusterNotFound: #{cluster_id}" if cluster.nil?

      cluster.db_cluster_members.reject(&:is_cluster_writer).map(&:db_instance_identifier)
    end

    def query_instance_id(conn, deployment: nil, engine: nil)
      deployment ||= TestEnvironment.current.deployment
      engine ||= TestEnvironment.current.engine

      case deployment
      when DatabaseEngineDeployment::AURORA, DatabaseEngineDeployment::AURORA_GLOBAL
        query_aurora_instance_id(conn, engine)
      when DatabaseEngineDeployment::RDS_MULTI_AZ_CLUSTER
        query_multi_az_instance_id(conn, engine)
      else
        raise "query_instance_id not supported for deployment: #{deployment}"
      end
    end

    def self.query_host_role(conn, engine, deployment: nil)
      deployment ||= TestEnvironment.current&.deployment
      sql = reader_check_query(engine, deployment)
      driver  = Integration::RdsTestUtility.active_test_driver(engine)
      dialect = AwsAdvancedRubyDriverWrapper::DriverDialects::DriverDialectManager
                .get_dialect(Integration::RdsTestUtility.dialect_for_driver(driver))
      row = dialect.execute(conn, sql).first
      value = row&.values&.first
      raise "Host role query returned no rows: #{sql}" if row.nil?

      TRUE_VALUES.include?(value) ? :reader : :writer
    end

    # The read-only signal that identifies a reader differs by engine and deployment. Aurora MySQL
    # reports it through @@innodb_read_only, whereas an RDS Multi-AZ cluster MySQL reader reports
    # @@read_only (its @@innodb_read_only stays 0). PostgreSQL reports recovery state the same way
    # across deployments. This mirrors the reader query each engine dialect uses internally.
    def self.reader_check_query(engine, deployment)
      case engine
      when DatabaseEngine::PG
        'SELECT pg_catalog.pg_is_in_recovery()'
      when DatabaseEngine::MYSQL
        deployment == DatabaseEngineDeployment::RDS_MULTI_AZ_CLUSTER ? 'SELECT @@read_only' : 'SELECT @@innodb_read_only'
      else
        raise "Unsupported engine: #{engine}"
      end
    end

    def self.sleep_sql(engine = nil)
      engine ||= TestEnvironment.current.engine
      case engine
      when DatabaseEngine::PG then ->(seconds) { "SELECT pg_catalog.pg_sleep(#{seconds})" }
      when DatabaseEngine::MYSQL then ->(seconds) { "SELECT SLEEP(#{seconds})" }
      else raise "InvalidDatabaseEngine: #{engine}"
      end
    end

    def self.instance_id_query(engine = nil)
      engine ||= TestEnvironment.current.engine
      case engine
      when DatabaseEngine::MYSQL then 'SELECT @@aurora_server_id'
      when DatabaseEngine::PG then 'SELECT pg_catalog.aurora_db_instance_identifier()'
      else raise "Unsupported engine: #{engine}"
      end
    end

    def instance_ids(host: nil)
      env = TestEnvironment.current
      case env.deployment
      when DatabaseEngineDeployment::AURORA
        aurora_instance_ids(host)
      when DatabaseEngineDeployment::RDS_MULTI_AZ_CLUSTER
        multi_az_instance_ids(host)
      else
        raise "instance_ids not supported for deployment: #{env.deployment}"
      end
    end

    # Waits for every known instance in instance_ids to accept a connection. timeout_secs bounds the call as a
    # whole rather than each instance, so the worst case does not grow with the number of instances in the cluster.
    # db_info selects the cluster the instances belong to (and the credentials to connect with); it defaults to the
    # primary cluster, and GDB callers pass the secondary cluster's database info to check that region.
    def make_sure_instances_up(instance_ids, timeout_secs: DEFAULT_INSTANCES_UP_TIMEOUT_SECS,
                               db_info: TestEnvironment.current.database_info)
      suffix = db_info.instance_endpoint_suffix
      port = db_info.instance_endpoint_port
      known_hosts = db_info.instances.to_set(&:host)
      deadline = Time.now + timeout_secs
      instance_ids.each do |id|
        host = "#{id}.#{suffix}"
        next unless known_hosts.include?(host)

        instance_info = TestInstanceInfo.new('instanceId' => id, 'host' => host, 'port' => port)
        loop do
          open_connection(instance_info, db_info: db_info).tap(&:close)
          break
        rescue StandardError
          raise "Instance #{id} did not come up within #{timeout_secs} seconds" if Time.now >= deadline

          sleep(1)
        end
      end
    end

    def self.create_user(conn, username, password)
      raise ArgumentError, "Invalid username: #{username}" unless username.match?(/\A\w+\z/)

      engine = TestEnvironment.current.engine
      escaped_password = case engine
                         when DatabaseEngine::PG    then conn.escape_string(password)
                         when DatabaseEngine::MYSQL then conn.escape(password)
                         else raise "InvalidDatabaseEngine: #{engine}"
                         end
      sql = case engine
            when DatabaseEngine::PG    then "CREATE USER #{username} WITH PASSWORD '#{escaped_password}'"
            when DatabaseEngine::MYSQL then "CREATE USER #{username} IDENTIFIED BY '#{escaped_password}'"
            end
      driver  = Integration::RdsTestUtility.active_test_driver(engine)
      dialect = AwsAdvancedRubyDriverWrapper::DriverDialects::DriverDialectManager
                .get_dialect(Integration::RdsTestUtility.dialect_for_driver(driver))
      dialect.execute(conn, sql)
    end

    def assert_first_query_throws(conn, exception_cls, deployment: nil, engine: nil)
      deployment ||= TestEnvironment.current.deployment
      engine     ||= TestEnvironment.current.engine
      query_instance_id(conn, deployment: deployment, engine: engine)
      raise "Expected #{exception_cls} to be raised but nothing was raised"
    rescue exception_cls
      # expected — test passes
    end

    def db_cluster_by_arn(cluster_arn)
      @client.describe_db_clusters(filters: [{ name: 'db-cluster-id', values: [cluster_arn] }]).db_clusters.first
    rescue Aws::RDS::Errors::DBClusterNotFoundFault
      nil
    end

    def db_instance_by_arn(instance_arn)
      @client.describe_db_instances(filters: [{ name: 'db-instance-id', values: [instance_arn] }]).db_instances.first
    rescue Aws::RDS::Errors::DBInstanceNotFound
      nil
    end

    # Triggers a Blue/Green Deployment switchover via the RDS API.
    def switchover_blue_green_deployment(bgd_id)
      @client.switchover_blue_green_deployment(
        blue_green_deployment_identifier: bgd_id
      )
    end

    # Retrieves a Blue/Green Deployment descriptor.
    # Returns nil if not found.
    def get_blue_green_deployment(bgd_id)
      resp = @client.describe_blue_green_deployments(
        blue_green_deployment_identifier: bgd_id
      )
      resp.blue_green_deployments.first
    rescue Aws::RDS::Errors::BlueGreenDeploymentNotFoundFault
      nil
    end

    # Resolves all blue and green instance endpoints for a Blue/Green Deployment.
    # Returns an array of endpoint hostnames (strings).
    #
    # For Aurora: queries both blue and green clusters for all instance endpoints.
    # For RDS Multi-AZ Instance: returns the blue and green instance endpoints directly.
    def get_blue_green_endpoints(bgd_id, deployment:, engine:)
      bg_deployment = get_blue_green_deployment(bgd_id)
      raise "Blue/Green Deployment not found: #{bgd_id}" if bg_deployment.nil?

      case deployment
      when DatabaseEngineDeployment::RDS_MULTI_AZ_INSTANCE
        get_rds_instance_bg_endpoints(bg_deployment)
      when DatabaseEngineDeployment::AURORA
        get_aurora_bg_endpoints(bg_deployment, engine)
      else
        raise "Unsupported deployment for BG endpoints: #{deployment}"
      end
    end

    def create_custom_endpoint(endpoint_id, cluster_id, instance_ids)
      @client.create_db_cluster_endpoint(
        db_cluster_endpoint_identifier: endpoint_id,
        db_cluster_identifier: cluster_id,
        endpoint_type: 'ANY',
        static_members: instance_ids
      )
    end

    def wait_until_custom_endpoint_available(endpoint_id, timeout_secs: 300)
      deadline = Time.now + timeout_secs
      loop do
        raise "Timeout waiting for custom endpoint '#{endpoint_id}' to become available" if Time.now > deadline

        endpoints = describe_custom_endpoints(endpoint_id)
        return endpoints.first if endpoints.size == 1 && endpoints.first.status == 'available'

        sleep(3)
      end
    end

    def modify_custom_endpoint(endpoint_id, static_members:)
      @client.modify_db_cluster_endpoint(
        db_cluster_endpoint_identifier: endpoint_id,
        static_members: static_members
      )
    end

    def wait_until_custom_endpoint_has_members(endpoint_id, members, timeout_secs: 1200)
      expected = members.to_set
      deadline = Time.now + timeout_secs
      loop do
        raise "Timeout waiting for custom endpoint '#{endpoint_id}' to have members #{members}" if Time.now > deadline

        endpoints = describe_custom_endpoints(endpoint_id)
        if endpoints.size == 1 && endpoints.first.status == 'available' &&
           endpoints.first.static_members.to_set == expected
          return endpoints.first
        end

        sleep(3)
      end
    end

    def delete_custom_endpoint(endpoint_id)
      @client.delete_db_cluster_endpoint(db_cluster_endpoint_identifier: endpoint_id)
    rescue Aws::RDS::Errors::DBClusterEndpointNotFoundFault
      # already gone
    end

    def simulate_temporary_failure(instance_name, delay_secs, failure_duration_secs)
      sleep(delay_secs) if delay_secs.positive?

      # Disable connectivity synchronously in the caller's thread so that any failure is raised
      # here instead of being silently swallowed in a background thread.
      disable_instance_connectivity(instance_name)

      # Re-enable in the background after the failure window so the test can observe failover while
      # the instance is unreachable. A failure to re-enable is logged rather than swallowed.
      thread = Thread.new do
        sleep(failure_duration_secs)
      ensure
        begin
          enable_instance_connectivity(instance_name)
        rescue StandardError => e
          TestUtils.logger.error("Failed to re-enable connectivity for #{instance_name}: #{e.message}")
        end
      end
      self.class.track_pending_failure(thread)
      thread
    end

    def disable_instance_connectivity(instance_name)
      if instance_name == '*'
        ProxyHelper.disable_all_connectivity
      else
        ProxyHelper.disable_proxy(instance_name)
      end
    end

    def enable_instance_connectivity(instance_name)
      if instance_name == '*'
        ProxyHelper.enable_all_connectivity
      else
        ProxyHelper.enable_proxy(instance_name)
      end
    end

    def self.aurora_engine_name(engine)
      case engine
      when DatabaseEngine::PG then 'aurora-postgresql'
      when DatabaseEngine::MYSQL then 'aurora-mysql'
      else raise "InvalidDatabaseEngine: #{engine}"
      end
    end

    # The driver to use for the utility's own native connections (open_connection). Maps each engine to
    # a single native driver; MySQL always uses mysql2 here regardless of the active test driver.
    def self.driver_for_engine(engine)
      case engine
      when DatabaseEngine::MYSQL then Integration::TestDriver::MYSQL2
      when DatabaseEngine::PG then Integration::TestDriver::PG
      else raise "Unsupported engine: #{engine}"
      end
    end

    # The driver whose dialect should run against a connection handed in by the test. That connection was
    # opened by the active test driver (mysql2 or trilogy for MySQL), so its dialect must match: running a
    # trilogy connection through the mysql2 dialect returns raw array rows and raises mysql2-specific
    # errors. Falls back to driver_for_engine when no compatible active driver is known. Mirrors how specs
    # compute +drv+ (current_driver || allowed_test_drivers.first).
    def self.active_test_driver(engine)
      env = TestEnvironment.current
      candidate = env&.current_driver || env&.allowed_test_drivers&.first
      return candidate if candidate && driver_compatible_with_engine?(candidate, engine)

      driver_for_engine(engine)
    end

    def self.driver_compatible_with_engine?(driver, engine)
      case engine
      when DatabaseEngine::MYSQL then [Integration::TestDriver::MYSQL2, Integration::TestDriver::TRILOGY].include?(driver)
      when DatabaseEngine::PG then driver == Integration::TestDriver::PG
      else false
      end
    end

    def self.dialect_for_driver(driver)
      case driver
      when Integration::TestDriver::MYSQL2 then :mysql2
      when Integration::TestDriver::TRILOGY then :trilogy
      when Integration::TestDriver::PG then :postgresql
      else raise "Unknown driver: #{driver}"
      end
    end

    def crash_instance(instance_id)
      env = TestEnvironment.current
      if env.deployment == DatabaseEngineDeployment::RDS_MULTI_AZ_CLUSTER
        simulate_temporary_failure(instance_id, 0, 5)
        sleep(1)
      else
        failover_cluster_and_wait_until_writer_changed
      end
    end

    # Per-attempt wait for the writer to change after a failover request. A real Aurora failover completes
    # within a couple of minutes, so 5 minutes is generous; combined with the retry loop this re-issues a
    # silently-dropped request rather than failing after a single long wait.
    WRITER_CHANGE_TIMEOUT_SECS = 300
    # Pause between failover attempts to let the cluster stabilize before re-issuing.
    FAILOVER_STABILIZATION_SECS = 10

    # Note that providing an explicit target_instance_id, while allowed, can result in flaky test results.
    # Aurora occasionally accepts the failover request (returning success) but does not actually perform
    # the failover, especially when failovers are triggered in rapid succession or shortly after another
    # cluster modification (e.g. creating a custom endpoint). This can cause the wait for the writer
    # change to time out.
    def failover_cluster_and_wait_until_writer_changed(max_retries: 3, target_instance_id: nil)
      cluster_id = TestEnvironment.current.cluster_name
      initial_writer_id = cluster_writer_instance_id(cluster_id)
      initial_cluster_ip = aurora_deployment? ? resolve_ip(cluster_endpoint_host) : nil

      writer_changed = false
      max_retries.times do |attempt|
        request_cluster_failover(cluster_id, target_instance_id)
        writer_changed = RetryHelper.retry_until(timeout_secs: WRITER_CHANGE_TIMEOUT_SECS, delay_secs: 5) do
          cluster_writer_instance_id(cluster_id) != initial_writer_id
        end
        break if writer_changed
        break if attempt == max_retries - 1

        # Pause to let the cluster settle, then re-check in case the writer changed during the pause.
        TestUtils.logger.warn("Failover attempt #{attempt + 1}/#{max_retries}: writer did not change, retrying")
        sleep(FAILOVER_STABILIZATION_SECS)
        writer_changed = cluster_writer_instance_id(cluster_id) != initial_writer_id
        break if writer_changed
      end

      raise "Writer did not change after #{max_retries} failover attempts" unless writer_changed

      wait_for_failover_to_settle(cluster_id, initial_writer_id, initial_cluster_ip)
    end

    # After the control plane reports a new writer, the cluster endpoint DNS can still resolve to the old
    # writer's IP for a while, and the demoted instance can briefly still report as the writer. A test that
    # reconnects through the cluster endpoint right after failover needs both to settle first, otherwise it
    # lands back on the old writer. Both waits are best-effort: if they time out we proceed rather than fail
    # the failover.
    def wait_for_failover_to_settle(cluster_id, initial_writer_id, initial_cluster_ip)
      return unless aurora_deployment?

      # Wait for the cluster endpoint DNS to stop resolving to the pre-failover IP. Skips the wait when the
      # initial resolution failed (nothing to compare against).
      RetryHelper.retry_until(timeout_secs: WRITER_CHANGE_TIMEOUT_SECS, delay_secs: 1) do
        initial_cluster_ip.nil? || resolve_ip(cluster_endpoint_host) != initial_cluster_ip
      end

      # Wait for the demoted instance to stop reporting as the writer in the cluster's member list.
      RetryHelper.retry_until(timeout_secs: WRITER_CHANGE_TIMEOUT_SECS, delay_secs: 1) do
        !instance_still_writer?(initial_writer_id, cluster_id)
      end

      wait_for_new_writer_to_stabilize(cluster_id, initial_writer_id)
    end

    # Number of consecutive polls that must agree on the same new writer id before it is considered stable.
    WRITER_STABILITY_CONSECUTIVE_CHECKS = 3
    # Delay between stability polls, in seconds.
    WRITER_STABILITY_POLL_SECS = 2

    # Polls the cluster's current writer until a new, non-nil writer id is observed.
    def wait_for_new_writer_to_stabilize(cluster_id, initial_writer_id)
      stable_writer_id = nil
      consecutive = 0

      RetryHelper.retry_until(timeout_secs: WRITER_CHANGE_TIMEOUT_SECS, delay_secs: WRITER_STABILITY_POLL_SECS) do
        current = current_writer_id_or_nil(cluster_id)

        if current.nil? || current == initial_writer_id
          # Not a new writer yet, reset.
          stable_writer_id = nil
          consecutive = 0
          next false
        end

        if current == stable_writer_id
          consecutive += 1
        else
          stable_writer_id = current
          consecutive = 1
        end

        consecutive >= WRITER_STABILITY_CONSECUTIVE_CHECKS
      end
    end

    def current_writer_id_or_nil(cluster_id)
      cluster_writer_instance_id(cluster_id)
    rescue StandardError
      nil
    end

    def aurora_deployment?
      TestEnvironment.current.deployment == DatabaseEngineDeployment::AURORA
    end

    def cluster_endpoint_host
      TestEnvironment.current.database_info.cluster_endpoint
    end

    def resolve_ip(host)
      Resolv.getaddress(host)
    rescue Resolv::ResolvError
      nil
    end

    # A transient describe failure is treated as "still writer" so the caller keeps waiting rather than
    # concluding the demotion finished early.
    def instance_still_writer?(instance_id, cluster_id)
      db_instance_writer?(instance_id, cluster_id: cluster_id)
    rescue StandardError
      true
    end

    # Issues a single failover_db_cluster request, tolerating transient failures. The cluster may still be
    # settling from a prior operation (a custom-endpoint change or an earlier failover), in which case
    # failover_db_cluster raises (e.g. InvalidDBClusterStateFault) or a transient networking error occurs.
    # Wait for the cluster to reach 'available' first, then retry the request a few times so a transient
    # failure does not fail the whole failover.
    def request_cluster_failover(cluster_id, target_instance_id, max_request_attempts: 10)
      max_request_attempts.times do
        wait_until_cluster_has_desired_status(cluster_id, 'available')

        params = { db_cluster_identifier: cluster_id }
        params[:target_db_instance_identifier] = target_instance_id if target_instance_id
        @client.failover_db_cluster(**params)
        return
      rescue StandardError => e
        TestUtils.logger.warn("failover_db_cluster request failed (#{e.message}), retrying")
        sleep(1)
      end

      raise "Failed to request a cluster failover for #{cluster_id} after #{max_request_attempts} attempts"
    end

    def sleep_sql(seconds)
      self.class.sleep_sql(TestEnvironment.current.engine).call(seconds)
    end

    # ---------------------------------------------------------------------------------------------
    # Global Database (GDB) cross-region tooling
    #
    # These helpers drive and observe a real cross-region transition of an Aurora Global Database.
    # ---------------------------------------------------------------------------------------------

    GLOBAL_TRANSITION_TIMEOUT_SECS = 900
    GLOBAL_TRANSITION_POLL_SECS = 15

    # Planned switchover of the global cluster to +target_cluster_id+. Waits until the target
    # cluster is the global writer.
    def switchover_global_cluster(target_cluster_id, timeout_secs: GLOBAL_TRANSITION_TIMEOUT_SECS)
      global_cluster_id = TestEnvironment.current.global_cluster_identifier
      raise 'No global cluster identifier configured' if global_cluster_id.nil?

      target_arn = cluster_arn(target_cluster_id)
      TestUtils.logger.info("GDB switchover: #{global_cluster_id} -> #{target_cluster_id}")
      request_global_switchover(global_cluster_id, target_arn)
      wait_until_primary_cluster(target_cluster_id, timeout_secs: timeout_secs)
    end

    # RDS rejects a switchover while the global cluster or a member is still settling from a previous
    # transition, so wait for them to settle and retry the request, as request_cluster_failover does.
    def request_global_switchover(global_cluster_id, target_arn, max_request_attempts: 10)
      max_request_attempts.times do
        wait_until_global_members_available
        @client.switchover_global_cluster(
          global_cluster_identifier: global_cluster_id,
          target_db_cluster_identifier: target_arn
        )
        return
      rescue Aws::RDS::Errors::InvalidDBClusterStateFault, Aws::RDS::Errors::InvalidGlobalClusterStateFault => e
        TestUtils.logger.warn("switchover_global_cluster request failed (#{e.message}), retrying")
        sleep(GLOBAL_TRANSITION_POLL_SECS)
      end

      raise "Failed to request a global switchover for #{global_cluster_id} after #{max_request_attempts} attempts"
    end

    # Waits until the global cluster and every member cluster report 'available', querying each member
    # in its own region.
    def wait_until_global_members_available
      env = TestEnvironment.current
      wait_until_global_cluster_available(env.global_cluster_identifier) if env.global_cluster_identifier
      [env.cluster_name, env.secondary_cluster_identifier].compact.each do |cluster_id|
        util = cluster_id == env.secondary_cluster_identifier ? self.class.secondary_utility : self
        util.wait_until_cluster_has_desired_status(cluster_id, 'available')
      end
    end

    def wait_until_global_cluster_available(global_cluster_id, timeout_secs: GLOBAL_TRANSITION_TIMEOUT_SECS)
      deadline = Time.now + timeout_secs
      loop do
        status = @client.describe_global_clusters(global_cluster_identifier: global_cluster_id)
                        .global_clusters.first&.status
        return if status == 'available'

        raise "Timeout waiting for global cluster #{global_cluster_id} to become available" if Time.now > deadline

        sleep(GLOBAL_TRANSITION_POLL_SECS)
      end
    end

    # Polls the global cluster members until the expected region is home to the global writer.
    # +region_or_cluster_id+ may be a region id (e.g. 'us-west-2') or a cluster identifier.
    def wait_until_primary_region(region_or_cluster_id, timeout: GLOBAL_TRANSITION_TIMEOUT_SECS)
      cluster_id = cluster_id_for_region(region_or_cluster_id) || region_or_cluster_id
      wait_until_primary_cluster(cluster_id, timeout_secs: timeout)
    end

    # Waits until +cluster_id+ is the writer (primary) member of the global cluster.
    def wait_until_primary_cluster(cluster_id, timeout_secs: GLOBAL_TRANSITION_TIMEOUT_SECS)
      target_arn = cluster_arn(cluster_id)
      deadline = Time.now + timeout_secs
      loop do
        writer_arn = global_writer_cluster_arn
        return if writer_arn && arns_match?(writer_arn, target_arn)

        raise "Timeout waiting for #{cluster_id} to become the global primary" if Time.now > deadline

        sleep(GLOBAL_TRANSITION_POLL_SECS)
      end
    end

    # Classifies a landed instance id as region A (:primary) or region B (:secondary) by cluster
    # membership. Tolerant of rebuilt-region id changes because it queries live cluster membership
    # rather than a remembered id list. Returns :primary, :secondary, or nil if not found.
    def region_of_instance(instance_id)
      env = TestEnvironment.current
      return :primary if cluster_contains_instance?(self, env.cluster_name, instance_id)

      secondary_cluster_id = env.secondary_cluster_identifier
      if secondary_cluster_id
        secondary = self.class.secondary_utility
        return :secondary if cluster_contains_instance?(secondary, secondary_cluster_id, instance_id)
      end

      nil
    end

    # Writer/reader classification of an instance against the given cluster (defaults to the primary
    # cluster). Uses the correct-region client based on the cluster identifier. Returns :writer or
    # :reader.
    def instance_role(instance_id, cluster_id: nil)
      env = TestEnvironment.current
      cluster_id ||= env.cluster_name
      util = cluster_id == env.secondary_cluster_identifier ? self.class.secondary_utility : self
      util.db_instance_writer?(instance_id, cluster_id: cluster_id) ? :writer : :reader
    end

    # Builds the wrapper connection props for one multiplexed GDB connection. Each connection gets a
    # distinct +cluster_id+ so connections don't share a topology cache, plus its own home-region and
    # mode configuration. +extra_props+ is merged last so callers can override anything.
    #
    # @param cluster_id [String] unique cluster id for this connection's topology cache
    # @param home_region [String] the failover home region
    # @param in_home_mode [String, nil] value for in_home_failover_mode
    # @param out_of_home_mode [String, nil] value for out_of_home_failover_mode
    # @param accessible_regions [Array<String>, String, nil] accessible regions restriction
    # @param instance_host_patterns [String, nil] override for global_cluster_instance_host_patterns
    # @param extra_props [Hash] additional/override props
    def self.gdb_wrapper_props(cluster_id:, home_region:, in_home_mode: nil, out_of_home_mode: nil,
                               accessible_regions: nil, instance_host_patterns: nil, extra_props: {})
      pd = AwsAdvancedRubyDriverWrapper::PropertyDefinition
      props = {
        pd::PLUGINS.name => 'gdb_failover',
        pd::CLUSTER_ID.name => cluster_id,
        pd::FAILOVER_HOME_REGION.name => home_region
      }
      props[pd::IN_HOME_FAILOVER_MODE.name] = in_home_mode if in_home_mode
      props[pd::OUT_OF_HOME_FAILOVER_MODE.name] = out_of_home_mode if out_of_home_mode
      if accessible_regions
        regions = accessible_regions.is_a?(Array) ? accessible_regions.join(',') : accessible_regions
        props[pd::ACCESSIBLE_REGIONS.name] = regions
      end
      props[pd::GLOBAL_CLUSTER_INSTANCE_HOST_PATTERNS.name] = instance_host_patterns if instance_host_patterns
      props.merge(extra_props)
    end

    # Builds the two-region global_cluster_instance_host_patterns string from the current environment.
    # Format: "[primaryRegion]?.primarySuffix:port,[secondaryRegion]?.secondarySuffix:port".
    def self.global_instance_host_patterns
      env = TestEnvironment.current
      info = env.database_info
      primary_port = info.instances.first&.port
      patterns = ["[#{env.primary_region}]?.#{info.instance_endpoint_suffix}:#{primary_port}"]
      if env.secondary_region && env.secondary_instance_endpoint_suffix
        secondary_port = env.secondary_instances.first&.port || primary_port
        patterns << "[#{env.secondary_region}]?.#{env.secondary_instance_endpoint_suffix}:#{secondary_port}"
      end
      patterns.join(',')
    end

    # Same as +global_instance_host_patterns+ but built from the *proxied* endpoints (Toxiproxy).
    def self.global_proxy_instance_host_patterns
      env = TestEnvironment.current
      info = env.proxy_database_info
      primary_port = info.instances.first&.port
      patterns = ["[#{env.primary_region}]?.#{info.instance_endpoint_suffix}:#{primary_port}"]
      secondary = env.secondary_proxy_database_info
      if env.secondary_region && secondary
        secondary_port = secondary.instances.first&.port || primary_port
        patterns << "[#{env.secondary_region}]?.#{secondary.instance_endpoint_suffix}:#{secondary_port}"
      end
      patterns.join(',')
    end

    private

    # Returns the ARN of the global cluster's current writer member, or nil.
    def global_writer_cluster_arn
      global_cluster_id = TestEnvironment.current.global_cluster_identifier
      gc = @client.describe_global_clusters(global_cluster_identifier: global_cluster_id)
                  .global_clusters.first
      return nil if gc.nil?

      writer = gc.global_cluster_members.find(&:is_writer)
      writer&.db_cluster_arn
    rescue Aws::RDS::Errors::GlobalClusterNotFoundFault
      nil
    end

    # Resolves a cluster identifier to its ARN, using the correct-region client.
    def cluster_arn(cluster_id)
      env = TestEnvironment.current
      util = cluster_id == env.secondary_cluster_identifier ? self.class.secondary_utility : self
      cluster = util.db_cluster(cluster_id)
      raise "ClusterNotFound: #{cluster_id}" if cluster.nil?

      cluster.db_cluster_arn
    end

    # Maps a region id to the matching cluster identifier (primary or secondary) for the current
    # environment, or nil if the argument doesn't look like a region.
    def cluster_id_for_region(region_or_cluster_id)
      env = TestEnvironment.current
      case region_or_cluster_id
      when env.primary_region then env.cluster_name
      when env.secondary_region then env.secondary_cluster_identifier
      end
    end

    def cluster_contains_instance?(util, cluster_id, instance_id)
      cluster = util.db_cluster(cluster_id)
      return false if cluster.nil?

      cluster.db_cluster_members.any? { |m| m.db_instance_identifier == instance_id }
    end

    # Compares two cluster ARNs by their trailing cluster identifier, tolerating account/region
    # formatting differences.
    def arns_match?(arn_a, arn_b)
      return false if arn_a.nil? || arn_b.nil?

      arn_a == arn_b || arn_a.split(':').last == arn_b.split(':').last
    end

    def get_rds_instance_bg_endpoints(bg_deployment)
      blue_instance = db_instance_by_arn(bg_deployment.source)
      raise 'Blue instance not found from BG deployment source ARN' if blue_instance.nil?

      green_instance = db_instance_by_arn(bg_deployment.target)
      raise 'Green instance not found from BG deployment target ARN' if green_instance.nil?

      [blue_instance.endpoint.address, green_instance.endpoint.address]
    end

    def get_aurora_bg_endpoints(bg_deployment, _engine)
      # Blue cluster instances
      blue_cluster = db_cluster_by_arn(bg_deployment.source)
      raise 'Blue cluster not found from BG deployment source ARN' if blue_cluster.nil?

      env = TestEnvironment.current
      endpoints = env.database_info.instances.map(&:host)

      # Green cluster instances
      green_cluster = db_cluster_by_arn(bg_deployment.target)
      raise 'Green cluster not found from BG deployment target ARN' if green_cluster.nil?

      green_instance_ids = aurora_instance_ids(green_cluster.endpoint)
      raise "Can't find green cluster instances for #{green_cluster.endpoint}" if green_instance_ids.empty?

      instance_pattern = AwsAdvancedRubyDriverWrapper::Utils::RdsUtils.rds_instance_host_pattern(green_cluster.endpoint)
      green_instance_ids.each do |instance_id|
        endpoints << instance_pattern.sub('?', instance_id)
      end

      endpoints
    end

    def query_aurora_instance_id(conn, engine)
      sql = self.class.instance_id_query(engine)
      row = execute(conn, sql, self.class.active_test_driver(engine)).first
      # Every driver dialect's #execute yields Hash rows (mysql2/pg and the trilogy dialect's each_hash
      # output), so take the first value. Callers like verify_writer expect a scalar id, not the row.
      row&.values&.first
    end

    def query_multi_az_instance_id(conn, engine)
      endpoint_sql = case engine
                     when DatabaseEngine::MYSQL
                       'SELECT endpoint FROM mysql.rds_topology WHERE id=(SELECT @@server_id)'
                     when DatabaseEngine::PG
                       'SELECT endpoint FROM rds_tools.show_topology() WHERE id=(SELECT dbi_resource_id FROM rds_tools.dbi_resource_id())'
                     else raise "Unsupported engine: #{engine}"
                     end
      driver = self.class.active_test_driver(engine)
      row = execute(conn, endpoint_sql, driver).first
      # See query_aurora_instance_id: dialect rows are Hashes, so take the first value.
      endpoint = row&.values&.first
      endpoint.split('.').first
    end

    def execute(conn, sql, driver)
      AwsAdvancedRubyDriverWrapper::DriverDialects::DriverDialectManager
        .get_dialect(self.class.dialect_for_driver(driver))
        .execute(conn, sql)
    end

    def open_connection(instance_info, host: nil, db_info: TestEnvironment.current.database_info)
      env = TestEnvironment.current
      driver = self.class.driver_for_engine(env.engine)
      params = Integration::DriverHelper.native_config(
        driver,
        host: host || instance_info.host,
        port: instance_info.port,
        user: db_info.username,
        password: db_info.password,
        dbname: db_info.default_dbname
      )
      Integration::DriverHelper.native_connect(driver, **params, connect_timeout: 10)
    end

    def describe_custom_endpoints(endpoint_id)
      @client.describe_db_cluster_endpoints(
        db_cluster_endpoint_identifier: endpoint_id,
        filters: [{ name: 'db-cluster-endpoint-type', values: ['custom'] }]
      ).db_cluster_endpoints
    end

    def aurora_instance_ids(host)
      env = TestEnvironment.current
      sql = aurora_topology_sql(env.engine)
      driver = self.class.driver_for_engine(env.engine)
      conn = open_connection(env.writer, host: host)
      execute(conn, sql, driver).map do |row|
        row.is_a?(Hash) ? (row['SERVER_ID'] || row[:server_id] || row.values.first) : row[0]
      end
    ensure
      conn&.close
    end

    def multi_az_instance_ids(host)
      env = TestEnvironment.current
      cluster_instance = TestInstanceInfo.new(
        'host' => env.database_info.cluster_endpoint,
        'port' => env.database_info.cluster_endpoint_port
      )
      conn = open_connection(cluster_instance, host: host)

      driver = self.class.driver_for_engine(env.engine)
      execute(conn, multi_az_topology_sql(env.engine, multi_az_writer_id(conn, driver, env.engine)), driver).map do |row|
        endpoint = row.is_a?(Hash) ? (row['endpoint'] || row[:endpoint] || row.values[1]) : row[1]
        endpoint.split('.').first
      end
    ensure
      conn&.close
    end

    # Returns the writer instance's id (its value in mysql.rds_topology / rds_tools.show_topology()),
    # used to order the topology so the writer sorts first. When connected to a reader the writer id
    # comes from the replication source; when connected to the writer that query is empty, so we fall
    # back to the connection's own instance id. Must return a scalar (not the whole result row) so the
    # topology ORDER BY can match it against the id column.
    def multi_az_writer_id(conn, driver, engine)
      case engine
      when DatabaseEngine::MYSQL
        replica_status = execute(conn, 'SHOW REPLICA STATUS', driver).first
        return row_value(replica_status, 'Source_Server_Id') if replica_status

        row_value(execute(conn, 'SELECT @@server_id AS writer_id', driver).first, 'writer_id')
      when DatabaseEngine::PG
        source = execute(conn, 'SELECT multi_az_db_cluster_source_dbi_resource_id ' \
                               'FROM rds_tools.multi_az_db_cluster_source_dbi_resource_id()', driver).first
        return row_value(source, 'multi_az_db_cluster_source_dbi_resource_id') if source

        row_value(execute(conn, 'SELECT dbi_resource_id FROM rds_tools.dbi_resource_id()', driver).first,
                  'dbi_resource_id')
      else raise "Unsupported engine: #{engine}"
      end
    end

    # Extracts a single scalar value from a driver result row, tolerating Hash rows (string or symbol
    # keys) and array-shaped rows.
    def row_value(row, key)
      return nil if row.nil?
      return row[key] || row[key.to_sym] || row.values.first if row.is_a?(Hash)

      row[0]
    end

    def aurora_topology_sql(engine)
      case engine
      when DatabaseEngine::MYSQL
        "SELECT SERVER_ID, SESSION_ID FROM information_schema.replica_host_status ORDER BY IF(SESSION_ID = 'MASTER_SESSION_ID', 0, 1)"
      when DatabaseEngine::PG
        'SELECT SERVER_ID, SESSION_ID FROM pg_catalog.aurora_replica_status() ' \
        "ORDER BY CASE WHEN SESSION_ID OPERATOR(pg_catalog.=) 'MASTER_SESSION_ID' THEN 0 ELSE 1 END"
      else raise "Unsupported engine: #{engine}"
      end
    end

    def multi_az_topology_sql(engine, writer_id)
      case engine
      when DatabaseEngine::MYSQL
        "SELECT id, endpoint, port FROM mysql.rds_topology ORDER BY id = '#{writer_id}' DESC"
      when DatabaseEngine::PG
        "SELECT id, endpoint, port FROM rds_tools.show_topology() ORDER BY id OPERATOR(pg_catalog.=) '#{writer_id}' DESC"
      else raise "Unsupported engine: #{engine}"
      end
    end
  end
end
