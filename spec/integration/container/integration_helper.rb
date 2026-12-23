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

require 'resolv'
require 'aws_advanced_ruby_driver_wrapper/postgresql'
require 'aws_advanced_ruby_driver_wrapper/mysql'

require_relative 'utils/condition_checker'
require_relative 'utils/connection_utils'
require_relative 'utils/database_engine_deployment'
require_relative 'utils/log_obfuscator'
require_relative 'utils/proxy_helper'
require_relative 'utils/rds_test_utility'
require_relative 'utils/spec_helper'
require_relative 'utils/test_environment'
require_relative 'utils/test_environment_features'

module Integration
  module IntegrationHelper
    AwsAdvancedRubyDriverWrapper.logger.level = Logger::DEBUG
    # Obfuscate RDS endpoints in the wrapper's own logs (the bulk of integration log output) so CI logs do
    # not leak the cluster's DNS domain. This only touches the test-run logger, not the wrapper's defaults.
    LogObfuscator.install(AwsAdvancedRubyDriverWrapper.logger)
    $stderr.sync = true
    $stdout.sync = true

    LOGGER = LogObfuscator.install(Logger.new($stdout, progname: 'Integration::IntegrationHelper'))

    # Runs before each example. Call from a before(:each) hook in integration specs.
    def self.setup_test(current_driver: nil, test_name: nil)
      env = TestEnvironment.current
      env.current_driver = current_driver

      LOGGER.info("Starting test preparation for: #{test_name}")

      if env.features.include?(TestEnvironmentFeatures::NETWORK_OUTAGES_ENABLED)
        # A previous example may have left a simulated failure pending, whose background thread re-enables
        # connectivity once its window closes. Waiting for it here keeps that re-enable from landing in the
        # middle of this example, after the outage this example sets up.
        RdsTestUtility.await_pending_failures
        ProxyHelper.enable_all_connectivity
        ProxyHelper.clear_all_latencies
      end

      deployment = env.deployment
      if deployment == DatabaseEngineDeployment::AURORA_GLOBAL
        wait_for_global_members_up(env)
        # Stops the topology monitors earlier examples left running, so they don't keep polling both regions
        # in the background of this example.
        reset_caches
        return
      end
      unless [DatabaseEngineDeployment::AURORA, DatabaseEngineDeployment::RDS_MULTI_AZ_CLUSTER].include?(deployment)
        reset_caches
        return
      end

      rds_utility = RdsTestUtility.new(env.aurora_region, endpoint: env.rds_endpoint)
      rds_utility.wait_until_cluster_has_desired_status(env.cluster_name, 'available')

      # Wait up to 5 minutes for cluster API topology to match SQL topology
      num_instances = env.num_of_instances
      instances = wait_for_instances(rds_utility, num_instances, env.cluster_name)

      current_writer = instances.first

      rds_utility.make_sure_instances_up(instances)

      env.database_info.move_instance_first(current_writer)
      env.proxy_database_info&.move_instance_first(current_writer)

      # Wait up to 5 minutes for the cluster endpoint DNS to resolve to the writer
      cluster_endpoint = env.database_info.cluster_endpoint
      writer_host = env.database_info.instances.first.host
      wait_for_dns(cluster_endpoint, writer_host)

      reset_caches
    end

    # Waits for a Global Database to settle before an example runs. A planned switchover reports done once
    # the target is the global writer, while the demoted cluster's instances may still be restarting, so the
    # next example can find a member cluster that refuses connections. The cluster status is not a reliable
    # signal that its instances accept connections, so this also opens a connection to every instance in
    # both regions. Both regions share one instance-check deadline so the worst-case wait does not double.
    def self.wait_for_global_members_up(env)
      rds_utility = RdsTestUtility.utility
      rds_utility.wait_until_global_members_available

      deadline = Time.now + RdsTestUtility::DEFAULT_INSTANCES_UP_TIMEOUT_SECS
      rds_utility.make_sure_instances_up(env.database_info.instances.map(&:instance_id),
                                         timeout_secs: RdsTestUtility::DEFAULT_INSTANCES_UP_TIMEOUT_SECS)
      return unless env.secondary_database_info

      rds_utility.make_sure_instances_up(
        env.secondary_instances.map(&:instance_id),
        timeout_secs: [deadline - Time.now, 1].max,
        db_info: env.secondary_database_info
      )
    end
    private_class_method :wait_for_global_members_up

    # Re-enables all connectivity on suite teardown.
    def self.teardown_session
      RdsTestUtility.await_pending_failures
      ProxyHelper.enable_all_connectivity
      ProxyHelper.clear_all_latencies
    end

    # Isolates topology state between examples. Every wrapper connection keys its topology cache and its
    # cluster-topology monitor on the CLUSTER_ID property, which the harness fixes to env.cluster_name for
    # all tests (see spec_helper.rb). Left alone, one example's cached topology - and its still-running
    # monitor, which keeps repopulating that cache entry - leaks into the next, so a test that expects an
    # unreachable cluster can instead reach a stale-but-live host and see FailoverSuccessError.
    #
    # CoreServices.reset! stops all monitors (joining their threads) and then swaps in fresh
    # event/storage/monitor services, so no monitor can repopulate the cache mid-reset. clear_caches then
    # wipes the remaining module-level caches (RDS URL/DNS regexes, endpoint dialects, host id cache) that
    # CoreServices does not own.
    def self.reset_caches
      AwsAdvancedRubyDriverWrapper::Services::CoreServices.reset!
      AwsAdvancedRubyDriverWrapper.clear_caches
    end
    private_class_method :reset_caches

    def self.wait_for_instances(rds_utility, num_instances, cluster_name)
      instances = []
      deadline = Time.now + 300
      # Try to fetch the topology through the writer instance endpoint first. The instance may be restarting due to
      # a previous failover test, so try the cluster endpoint if the writer instance endpoint fails.
      topology_hosts = [TestEnvironment.current.writer.host, TestEnvironment.current.database_info.cluster_endpoint]
      loop do
        instances = []
        topology_hosts.each do |host|
          instances = rds_utility.instance_ids(host: host)
          break unless instances.empty?
        rescue StandardError => e
          LOGGER.warn("ExceptionWhileObtainingInstanceIDs: #{e.message}")
          instances = []
        end
        writer_ok = instances.size >= num_instances &&
                    !instances.empty? &&
                    rds_utility.db_instance_writer?(instances.first, cluster_id: cluster_name)
        break if writer_ok
        break if Time.now >= deadline

        sleep(5)
      end
      raise 'No instances found after waiting' if instances.empty?

      instances
    end
    private_class_method :wait_for_instances

    def self.wait_for_dns(cluster_endpoint, writer_host)
      deadline = Time.now + 300
      loop do
        cluster_ip = begin
          Resolv.getaddress(cluster_endpoint)
        rescue StandardError
          nil
        end
        writer_ip = begin
          Resolv.getaddress(writer_host)
        rescue StandardError
          nil
        end
        break if cluster_ip && cluster_ip == writer_ip
        break if Time.now >= deadline

        sleep(5)
      end
      cluster_ip = begin
        Resolv.getaddress(cluster_endpoint)
      rescue StandardError
        nil
      end
      writer_ip = begin
        Resolv.getaddress(writer_host)
      rescue StandardError
        nil
      end
      return if cluster_ip == writer_ip

      raise "Cluster endpoint #{cluster_endpoint} (#{cluster_ip}) does not resolve to writer #{writer_host} (#{writer_ip})"
    end
    private_class_method :wait_for_dns
  end
end
