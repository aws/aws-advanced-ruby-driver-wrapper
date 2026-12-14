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

require_relative '../../spec_helper'
require 'aws_advanced_ruby_driver_wrapper/monitoring/cluster_topology_monitor'
require 'aws_advanced_ruby_driver_wrapper/host/host_info'
require 'aws_advanced_ruby_driver_wrapper/host/host_role'
require 'aws_advanced_ruby_driver_wrapper/host/host_availability'
require 'aws_advanced_ruby_driver_wrapper/utils/events/monitor_reset_event'
require 'aws_advanced_ruby_driver_wrapper/utils/events/batching_event_publisher'
require 'aws_advanced_ruby_driver_wrapper/utils/storage/storage_service'

RSpec.describe AwsAdvancedRubyDriverWrapper::Monitoring::ClusterTopologyMonitor do
  let(:cluster_id) { 'test-cluster' }
  let(:writer_host) do
    AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(
      host: 'writer.cluster.us-east-1.rds.amazonaws.com',
      port: 5432,
      role: AwsAdvancedRubyDriverWrapper::Host::HostRole::WRITER,
      id: 'writer-instance'
    )
  end
  let(:reader_host) do
    AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(
      host: 'reader.cluster.us-east-1.rds.amazonaws.com',
      port: 5432,
      role: AwsAdvancedRubyDriverWrapper::Host::HostRole::READER,
      id: 'reader-instance'
    )
  end
  let(:instance_template) do
    AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(
      host: '?.cluster.us-east-1.rds.amazonaws.com',
      port: 5432
    )
  end
  let(:topology) { [writer_host, reader_host] }
  let(:mock_connection) { instance_double('Connection', close: nil) }

  let(:event_publisher) { AwsAdvancedRubyDriverWrapper::Utils::Events::BatchingEventPublisher.new(message_interval_sec: 60) }
  let(:storage_service) { AwsAdvancedRubyDriverWrapper::Utils::Storage::StorageService.new(event_publisher: event_publisher) }

  let(:db_dialect) { instance_double('DbDialect') }
  let(:driver_dialect) { instance_double('DriverDialect', close_connection: nil, apply_monitoring_defaults: nil, closed?: false) }
  let(:dialect_service) { instance_double('DialectService', db_dialect: db_dialect, driver_dialect: driver_dialect) }

  before { allow(dialect_service).to receive(:with_monitoring_query_timeout) { |_conn, _props, &block| block.call } }
  let(:connection_config) do
    instance_double('ConnectionConfig', wrapper_props: {
                      cluster_topology_refresh_rate_sec: 0.1,
                      cluster_topology_high_refresh_rate_sec: 0.05,
                      cluster_topology_max_instance_monitors: 16
                    }, initial_host_info: instance_template)
  end
  let(:connection_service) do
    instance_double('ConnectionService', config: connection_config, wrapper_props: connection_config.wrapper_props,
                                         initial_host_info: instance_template)
  end
  let(:plugin_manager) { instance_double('PluginManager') }
  let(:service_container) do
    AwsAdvancedRubyDriverWrapper::Services::ServiceContainer.new(
      event_publisher: event_publisher,
      storage_service: storage_service,
      dialect_service: dialect_service,
      connection_service: connection_service,
      plugin_manager: plugin_manager
    )
  end

  let(:topology_utils) { instance_double('TopologyUtils') }

  subject(:monitor) do
    described_class.new(
      service_container: service_container,
      cluster_id: cluster_id,
      instance_template: instance_template,
      topology_utils: topology_utils,
      monitoring_driver_props: { host: 'localhost', port: 5432 },
      monitoring_wrapper_props: {}
    )
  end

  before do
    storage_service.register(:topology, ttl: 300)
    allow(topology_utils).to receive(:query_topology) { [writer_host, reader_host] }
    allow(topology_utils).to receive(:writer_instance?).and_return(true)
    allow(db_dialect).to receive(:host_role).and_return(AwsAdvancedRubyDriverWrapper::Host::HostRole::WRITER)
    allow(plugin_manager).to receive(:internal_connect).and_return(mock_connection)
  end

  after do
    monitor.stop if monitor.state == :running
    event_publisher.release_resources
    storage_service.shutdown
  end

  describe '#initialize' do
    it 'starts in panic mode (no verified writer)' do
      expect(monitor.send(:panic_mode?)).to be true
    end

    it 'stores the cluster_id' do
      expect(monitor.instance_variable_get(:@cluster_id)).to eq(cluster_id)
    end
  end

  describe '#force_refresh' do
    context 'when topology is updated within timeout' do
      it 'returns updated topology after monitor refreshes' do
        # Start monitor — it will enter panic mode, find the writer, and update the cache.
        # Since cache starts empty (nil), any write is a new reference.
        monitor.start
        sleep(0.05)

        result = monitor.force_refresh(false, 2.0)
        expect(result).not_to be_nil
        expect(result).to be_a(Array)
      end
    end

    context 'when verify_writer is true' do
      it 'clears the monitoring connection to trigger panic mode' do
        # Start monitor and let it establish a writer connection
        monitor.start
        sleep(0.3)

        # Now force_refresh with verify_writer — it nils the connection, re-enters panic,
        # finds the writer again, and writes a new topology object to the cache.
        result = monitor.force_refresh(true, 2.0)
        expect(result).not_to be_nil
      end
    end

    context 'when timeout expires' do
      it 'raises Timeout::Error' do
        # Don't start the monitor so no updates happen
        allow(topology_utils).to receive(:query_topology).and_return(nil)
        storage_service.set(:topology, cluster_id, topology)

        expect { monitor.force_refresh(false, 0.05) }.to raise_error(Timeout::Error)
      end
    end

    context 'when timeout_sec is 0' do
      it 'returns current hosts immediately' do
        storage_service.set(:topology, cluster_id, topology)
        result = monitor.force_refresh(false, 0)
        expect(result).to eq(topology)
      end
    end

    # These exercise wait_for_topology_update directly (force_refresh delegates to it). force_refresh resets
    # @verified_writer to false and relies on the running monitor thread to re-verify the writer, so we set up the
    # verified-writer state and drive the wait loop directly to keep the tests deterministic.
    context 'when verify_writer is true and the cached writer is stale' do
      let(:new_writer_host) do
        AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(
          host: 'new-writer.cluster.us-east-1.rds.amazonaws.com',
          port: 5432,
          role: AwsAdvancedRubyDriverWrapper::Host::HostRole::WRITER,
          id: 'new-writer-instance'
        )
      end

      it 'keeps waiting until the cached writer matches the verified writer' do
        # The monitor has verified the new writer directly, but the cache still reports the old writer.
        monitor.instance_variable_set(:@verified_writer, true)
        monitor.instance_variable_set(:@writer_info, new_writer_host)
        storage_service.set(:topology, cluster_id, [writer_host, reader_host])

        # A background writer updates the cache with the correct writer partway through the wait.
        updater = Thread.new do
          sleep(0.1)
          monitor.send(:update_topology_cache, [new_writer_host, reader_host])
        end

        result = monitor.send(:wait_for_topology_update, 2.0, true)
        updater.join
        expect(result.find { |h| h.role == AwsAdvancedRubyDriverWrapper::Host::HostRole::WRITER }.host)
          .to eq(new_writer_host.host)
      end

      it 'raises Timeout::Error when the cached writer never matches the verified writer' do
        monitor.instance_variable_set(:@verified_writer, true)
        monitor.instance_variable_set(:@writer_info, new_writer_host)
        storage_service.set(:topology, cluster_id, [writer_host, reader_host])

        # A new cache entry arrives, but the writer is still stale, so waiting must continue until timeout.
        updater = Thread.new do
          sleep(0.05)
          monitor.send(:update_topology_cache, [writer_host.deep_dup, reader_host])
        end

        expect { monitor.send(:wait_for_topology_update, 0.2, true) }.to raise_error(Timeout::Error)
        updater.join
      end

      it 'does not wait on a matching writer when verify_writer is false' do
        # Even though the cached writer is stale, a plain refresh returns as soon as a new entry is cached.
        monitor.instance_variable_set(:@verified_writer, true)
        monitor.instance_variable_set(:@writer_info, new_writer_host)
        storage_service.set(:topology, cluster_id, [writer_host, reader_host])

        updater = Thread.new do
          sleep(0.05)
          monitor.send(:update_topology_cache, [writer_host.deep_dup, reader_host])
        end

        result = monitor.send(:wait_for_topology_update, 2.0, false)
        updater.join
        expect(result.find { |h| h.role == AwsAdvancedRubyDriverWrapper::Host::HostRole::WRITER }.host)
          .to eq(writer_host.host)
      end
    end
  end

  describe 'query timeout' do
    def build_monitor(wrapper_props)
      described_class.new(
        service_container: service_container, cluster_id: cluster_id, instance_template: instance_template,
        topology_utils: topology_utils, monitoring_driver_props: { host: 'localhost', port: 5432 },
        monitoring_wrapper_props: wrapper_props
      )
    end

    it 'bounds the topology query with the monitor props' do
      build_monitor(pg_query_timeout_sec: 1.5).send(:query_topology, mock_connection)
      expect(dialect_service).to have_received(:with_monitoring_query_timeout).with(mock_connection, { pg_query_timeout_sec: 1.5 })
    end

    it 'bounds the host role check the same way' do
      build_monitor(pg_query_timeout_sec: 1.5).send(:check_host_role, mock_connection)
      expect(dialect_service).to have_received(:with_monitoring_query_timeout).with(mock_connection, { pg_query_timeout_sec: 1.5 })
    end
  end

  describe 'regular mode' do
    it 'periodically fetches topology and updates cache' do
      # Set up a verified writer connection so monitor is in regular mode
      monitor.instance_variable_get(:@monitoring_connection).set(mock_connection, close_old: false)
      monitor.instance_variable_set(:@verified_writer, true)
      monitor.instance_variable_set(:@writer_info, writer_host)

      monitor.start
      sleep(0.3) # Let a few cycles run

      expect(topology_utils).to have_received(:query_topology).at_least(:once)
      cached = storage_service.get(:topology, cluster_id)
      expect(cached).to eq(topology)
    end

    it 'enters panic mode when topology fetch fails' do
      monitor.instance_variable_get(:@monitoring_connection).set(mock_connection, close_old: false)
      monitor.instance_variable_set(:@verified_writer, true)

      allow(topology_utils).to receive(:query_topology).and_return(nil)

      monitor.start
      sleep(0.2)

      expect(monitor.send(:panic_mode?)).to be true
    end
  end

  describe 'panic mode' do
    it 'spawns host worker threads to find the writer' do
      monitor.start
      sleep(0.3)

      # The monitor should have attempted to connect and find the writer
      expect(db_dialect).to have_received(:host_role).at_least(:once)
    end

    it 'exits panic mode when writer is found' do
      monitor.start
      sleep(0.5)

      # With our mocks returning WRITER, the monitor should exit panic mode
      expect(monitor.send(:panic_mode?)).to be false
    end

    it 'caps host threads at max_host_threads' do
      many_hosts = Array.new(20) do |i|
        AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(
          host: "host-#{i}.cluster.us-east-1.rds.amazonaws.com",
          port: 5432,
          role: AwsAdvancedRubyDriverWrapper::Host::HostRole::READER,
          id: "instance-#{i}"
        )
      end
      allow(topology_utils).to receive(:query_topology).and_return(many_hosts)
      # Make host_role slow so threads stay alive
      allow(db_dialect).to receive(:host_role) do
        sleep(0.5)
        AwsAdvancedRubyDriverWrapper::Host::HostRole::READER
      end

      monitor.start
      sleep(0.3)

      submitted = monitor.instance_variable_get(:@instance_monitors)
      expect(submitted.size).to be <= 16
    end
  end

  describe 'instance monitor resilience' do
    it 'keeps monitoring after a reader topology query raises, so a restarting instance is still found as the writer' do
      roles = [AwsAdvancedRubyDriverWrapper::Host::HostRole::READER, AwsAdvancedRubyDriverWrapper::Host::HostRole::WRITER]
      allow(db_dialect).to receive(:host_role) { roles.size > 1 ? roles.shift : roles.first }
      # The instance drops the connection mid-query while it is promoted to writer.
      calls = 0
      allow(topology_utils).to receive(:query_topology) do
        calls += 1
        raise StandardError, 'SSL error: unexpected eof while reading' if calls == 1

        [writer_host, reader_host]
      end

      monitor.send(:instance_monitor, reader_host, Concurrent::AtomicBoolean.new(false))

      expect(monitor.instance_variable_get(:@instance_monitors_writer_info)).to eq(reader_host)
    end

    context 'connection ownership' do
      let(:stop) { Concurrent::AtomicBoolean.new(false) }
      let(:conn) { instance_double('Connection') }
      let(:registry) { monitor.instance_variable_get(:@instance_monitor_connections) }

      before do
        allow(plugin_manager).to receive(:internal_connect).and_return(conn)
        allow(driver_dialect).to receive(:closed?).and_return(false)
      end

      it 'closes its own connection exactly once when its role check fails' do
        allow(db_dialect).to receive(:host_role).and_raise(StandardError, 'Bad file descriptor')
        allow(monitor).to receive(:sleep)
        closes = 0
        allow(driver_dialect).to receive(:close_connection).with(conn) do
          closes += 1
          stop.make_true # stop after the first failed role check
        end

        monitor.send(:instance_monitor, reader_host, stop)

        expect(closes).to eq(1)
        expect(registry).to be_empty
      end

      it 'closes its own connection when stopped' do
        allow(db_dialect).to receive(:host_role).and_return(AwsAdvancedRubyDriverWrapper::Host::HostRole::READER)
        allow(topology_utils).to receive(:query_topology) do
          stop.make_true
          topology
        end
        allow(monitor).to receive(:sleep)

        monitor.send(:instance_monitor, reader_host, stop)

        expect(driver_dialect).to have_received(:close_connection).with(conn).once
      end

      it 'does not close a writer connection it handed over to the controller' do
        allow(db_dialect).to receive(:host_role).and_return(AwsAdvancedRubyDriverWrapper::Host::HostRole::WRITER)
        allow(topology_utils).to receive(:query_topology).and_return(topology)

        monitor.send(:instance_monitor, writer_host, stop)

        expect(monitor.instance_variable_get(:@instance_monitors_writer_conn).get).to be(conn)
        expect(driver_dialect).not_to have_received(:close_connection)
        expect(registry).to be_empty
        expect(stop).to be_true
      end

      it 'queries the writer topology before publishing the connection' do
        allow(db_dialect).to receive(:host_role).and_return(AwsAdvancedRubyDriverWrapper::Host::HostRole::WRITER)
        writer_conn = monitor.instance_variable_get(:@instance_monitors_writer_conn)
        published_during_query = nil
        allow(topology_utils).to receive(:query_topology) do
          published_during_query = writer_conn.get
          topology
        end

        monitor.send(:instance_monitor, writer_host, stop)

        expect(published_during_query).to be_nil
        expect(writer_conn.get).to be(conn)
      end

      it 'closes its own connection if the controller stops it while it queries the writer topology' do
        allow(db_dialect).to receive(:host_role).and_return(AwsAdvancedRubyDriverWrapper::Host::HostRole::WRITER)
        close_calls = 0
        allow(driver_dialect).to receive(:close_connection) { close_calls += 1 }
        closed_during_query = nil
        allow(topology_utils).to receive(:query_topology) do
          monitor.send(:close_instance_monitors) # what reset! does first
          closed_during_query = close_calls.positive?
          topology
        end
        monitor.send(:instance_monitor, writer_host, monitor.instance_variable_get(:@instance_monitors_stop))

        expect(closed_during_query).to be(false)
        expect(monitor.instance_variable_get(:@instance_monitors_writer_conn).get).to be_nil
        expect(driver_dialect).to have_received(:close_connection).with(conn).once
      end

      it 'leaves a connection already published as the writer to the controller if it is interrupted' do
        allow(db_dialect).to receive(:host_role).and_return(AwsAdvancedRubyDriverWrapper::Host::HostRole::WRITER)
        allow(topology_utils).to receive(:query_topology).and_return(topology)
        # Simulates Thread#kill arriving after the writer was published.
        allow(monitor).to receive(:update_topology_cache).and_raise(Exception, 'killed')

        expect { monitor.send(:instance_monitor, writer_host, stop) }.to raise_error(Exception, 'killed')

        expect(monitor.instance_variable_get(:@instance_monitors_writer_conn).get).to be(conn)
        expect(driver_dialect).not_to have_received(:close_connection)
      end

      it 'does not close a connection the controller already moved to the monitoring connection' do
        allow(db_dialect).to receive(:host_role).and_return(AwsAdvancedRubyDriverWrapper::Host::HostRole::WRITER)
        allow(topology_utils).to receive(:query_topology).and_return(topology)
        # The controller picks the writer up (writer_conn -> monitoring_connection), then the thread is killed.
        allow(monitor).to receive(:update_topology_cache) do
          monitor.instance_variable_get(:@monitoring_connection).set(conn, close_old: false)
          monitor.instance_variable_get(:@instance_monitors_writer_conn).set(nil, close_old: false)
          raise Exception, 'killed' # rubocop:disable Lint/RaiseException
        end

        expect { monitor.send(:instance_monitor, writer_host, stop) }.to raise_error(Exception, 'killed')

        expect(driver_dialect).not_to have_received(:close_connection)
      end

      it 'closes its connection when another monitor already found the writer' do
        other = instance_double('Connection')
        monitor.instance_variable_get(:@instance_monitors_writer_conn).set(other, close_old: false)
        allow(db_dialect).to receive(:host_role).and_return(AwsAdvancedRubyDriverWrapper::Host::HostRole::WRITER)

        monitor.send(:instance_monitor, writer_host, stop)

        expect(driver_dialect).to have_received(:close_connection).with(conn).once
        expect(driver_dialect).not_to have_received(:close_connection).with(other)
      end

      it 'does not remove a newer thread\'s registry entry when it exits' do
        newer = instance_double('Connection')
        allow(db_dialect).to receive(:host_role) do
          registry[reader_host.host] = newer # a newer monitor for the same host registers its connection
          stop.make_true
          AwsAdvancedRubyDriverWrapper::Host::HostRole::READER
        end
        allow(topology_utils).to receive(:query_topology).and_return(topology)
        allow(monitor).to receive(:sleep)

        monitor.send(:instance_monitor, reader_host, stop)

        expect(registry[reader_host.host]).to be(newer)
      end
    end
  end

  describe '#process_event' do
    it 'resets state when receiving MonitorResetEvent for this cluster' do
      monitor.instance_variable_get(:@monitoring_connection).set(mock_connection, close_old: false)
      monitor.instance_variable_set(:@verified_writer, true)

      event = AwsAdvancedRubyDriverWrapper::Utils::Events::MonitorResetEvent.new(
        cluster_id: cluster_id,
        endpoints: Set[instance_template.host]
      )
      monitor.process_event(event)

      expect(monitor.send(:panic_mode?)).to be true
    end

    it 'ignores events for other clusters' do
      monitor.instance_variable_get(:@monitoring_connection).set(mock_connection, close_old: false)
      monitor.instance_variable_set(:@verified_writer, true)

      event = AwsAdvancedRubyDriverWrapper::Utils::Events::MonitorResetEvent.new(
        cluster_id: 'other-cluster',
        endpoints: Set[instance_template.host]
      )
      monitor.process_event(event)

      expect(monitor.send(:panic_mode?)).to be false
    end
  end

  describe '#close' do
    it 'closes all connections' do
      conn1 = instance_double('Connection', close: nil)
      conn2 = instance_double('Connection', close: nil)
      monitor.instance_variable_get(:@monitoring_connection).set(conn1, close_old: false)
      monitor.instance_variable_get(:@instance_monitors_writer_conn).set(conn2, close_old: false)

      monitor.close

      expect(driver_dialect).to have_received(:close_connection).with(conn1)
      expect(driver_dialect).to have_received(:close_connection).with(conn2)
    end
  end

  describe '#release_after_fork' do
    it 'abandons every connection without closing any' do
      allow(driver_dialect).to receive(:abandon_connection)
      conn1 = instance_double('Connection')
      conn2 = instance_double('Connection')
      conn3 = instance_double('Connection')
      monitor.instance_variable_get(:@monitoring_connection).set(conn1, close_old: false)
      monitor.instance_variable_get(:@instance_monitors_writer_conn).set(conn2, close_old: false)
      monitor.instance_variable_get(:@instance_monitor_connections)['reader-1'] = conn3

      monitor.release_after_fork

      [conn1, conn2, conn3].each { |conn| expect(driver_dialect).to have_received(:abandon_connection).with(conn) }
      expect(driver_dialect).not_to have_received(:close_connection)
      expect(monitor.state).to eq(:stopped)
      expect(monitor.instance_variable_get(:@monitoring_connection).get).to be_nil
      expect(monitor.instance_variable_get(:@instance_monitors_writer_conn).get).to be_nil
      expect(monitor.instance_variable_get(:@instance_monitor_connections)).to be_empty
    end
  end

  describe 'stable reader topologies' do
    it 'accepts topology when all readers agree for the required duration' do
      # Simulate reader topologies being stored
      monitor.instance_variable_set(:@instance_monitor_topologies, {
                                      'reader-1' => topology,
                                      'reader-2' => topology
                                    })
      monitor.instance_variable_set(:@completed_one_cycle, {
                                      'writer-instance' => true,
                                      'reader-instance' => true,
                                      'reader-1' => true,
                                      'reader-2' => true
                                    })

      # Pre-populate stored hosts so the check has something to work with
      storage_service.set(:topology, cluster_id, topology)

      # First call starts the timer
      monitor.send(:check_stable_instance_monitor_topologies)
      expect(monitor.instance_variable_get(:@stable_start_time)).to be > 0

      # Simulate time passing beyond the stable duration
      monitor.instance_variable_set(
        :@stable_start_time,
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - described_class::STABLE_TOPOLOGIES_DURATION_SEC - 1
      )

      monitor.send(:check_stable_instance_monitor_topologies)

      # Timer should be reset after accepting
      expect(monitor.instance_variable_get(:@stable_start_time)).to eq(0)
    end

    it 'accepts topology when cluster has more hosts than max_instance_monitors' do
      # Simulate a cluster with 20 hosts but max_instance_monitors is 16 (default)
      extra_hosts = (1..20).map do |i|
        AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(
          host: "host-#{i}.cluster.us-east-1.rds.amazonaws.com", port: 5432,
          role: i == 1 ? AwsAdvancedRubyDriverWrapper::Host::HostRole::WRITER : AwsAdvancedRubyDriverWrapper::Host::HostRole::READER,
          id: "host-#{i}"
        )
      end
      storage_service.set(:topology, cluster_id, extra_hosts)

      # Only the first 16 have completed (matching max_instance_monitors)
      completed = extra_hosts.first(16).to_h { |h| [h.id, true] }
      monitor.instance_variable_set(:@completed_one_cycle, completed)

      # All monitored readers report the same topology
      reader_topos = extra_hosts.first(16).reject { |h| h.role == AwsAdvancedRubyDriverWrapper::Host::HostRole::WRITER }
                                .to_h { |h| [h.id, extra_hosts] }
      monitor.instance_variable_set(:@instance_monitor_topologies, reader_topos)

      # First call starts the timer
      monitor.send(:check_stable_instance_monitor_topologies)
      expect(monitor.instance_variable_get(:@stable_start_time)).to be > 0
    end

    it 'resets timer when topologies disagree' do
      topo_a = [writer_host, reader_host]
      topo_b = [writer_host] # Different

      monitor.instance_variable_set(:@instance_monitor_topologies, {
                                      'reader-1' => topo_a,
                                      'reader-2' => topo_b
                                    })
      monitor.instance_variable_set(:@completed_one_cycle, {
                                      'writer-instance' => true,
                                      'reader-instance' => true,
                                      'reader-1' => true,
                                      'reader-2' => true
                                    })
      monitor.instance_variable_set(:@stable_start_time, 12_345.0)
      storage_service.set(:topology, cluster_id, topology)

      monitor.send(:check_stable_instance_monitor_topologies)
      expect(monitor.instance_variable_get(:@stable_start_time)).to eq(0)
    end
  end

  describe 'backoff calculation' do
    it 'increases with attempts' do
      b0 = monitor.send(:calculate_backoff, 0)
      b3 = monitor.send(:calculate_backoff, 3)
      b6 = monitor.send(:calculate_backoff, 6)

      expect(b3).to be > b0
      expect(b6).to be > b3
    end

    it 'caps at MAX_BACKOFF_MS' do
      result = monitor.send(:calculate_backoff, 100)
      expect(result).to be <= described_class::MAX_BACKOFF_SEC
    end
  end

  describe '#cached_writer_verified? across a Blue/Green rename' do
    def host_info(host, id)
      AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(
        host: host, port: 5432, role: AwsAdvancedRubyDriverWrapper::Host::HostRole::WRITER, id: id
      )
    end

    # The writer the monitor probed directly is the blue identifier.
    let(:blue_writer) do
      host_info('bugbash-aurora-pg-1.ccricdd22p6y.us-east-2.rds.amazonaws.com', 'bugbash-aurora-pg-1')
    end

    # The freshly cached topology, queried from a green node during POST, carries green-prefixed ids.
    let(:green_cached_writer) do
      host_info('bugbash-aurora-pg-1-green-gp5sed.ccricdd22p6y.us-east-2.rds.amazonaws.com',
                'bugbash-aurora-pg-1-green-gp5sed')
    end

    before do
      monitor.instance_variable_set(:@verified_writer, true)
      monitor.instance_variable_set(:@writer_info, blue_writer)
    end

    it 'matches the green-prefixed cached writer to the verified blue writer' do
      expect(monitor.send(:cached_writer_verified?, [green_cached_writer])).to be(true)
    end

    it 'still matches when both sides are the same blue writer' do
      expect(monitor.send(:cached_writer_verified?, [blue_writer])).to be(true)
    end

    it 'does not match a green writer for a different instance' do
      other_green = host_info('bugbash-aurora-pg-2-green-0560wg.ccricdd22p6y.us-east-2.rds.amazonaws.com',
                              'bugbash-aurora-pg-2-green-0560wg')
      expect(monitor.send(:cached_writer_verified?, [other_green])).to be(false)
    end

    it 'returns false when no writer has been verified yet' do
      monitor.instance_variable_set(:@verified_writer, false)
      expect(monitor.send(:cached_writer_verified?, [green_cached_writer])).to be(false)
    end
  end

  describe '#open_any_connection_and_update_topology' do
    # initial_host_info here is the cluster endpoint template ('?.cluster...'); the topology's writer is
    # the instance writer_host ('writer.cluster...', id 'writer-instance').
    it 'records the writer instance from topology, not the cluster endpoint, when the connection is a writer' do
      result = monitor.send(:open_any_connection_and_update_topology)

      expect(result).to eq([writer_host, reader_host])
      expect(monitor.instance_variable_get(:@verified_writer)).to be(true)

      recorded = monitor.instance_variable_get(:@writer_info)
      expect(recorded.host).to eq(writer_host.host)
      expect(recorded.id).to eq('writer-instance')
      # Must not be the cluster endpoint (initial_host_info) - that never matches instance-level
      # topology entries and would block writer verification until timeout.
      expect(recorded.host).not_to eq(instance_template.host)
    end

    it 'does not mark a writer verified when the connected host is a reader' do
      allow(db_dialect).to receive(:host_role).and_return(AwsAdvancedRubyDriverWrapper::Host::HostRole::READER)

      monitor.send(:open_any_connection_and_update_topology)

      expect(monitor.instance_variable_get(:@verified_writer)).to be(false)
      expect(monitor.instance_variable_get(:@writer_info)).to be_nil
    end
  end

  describe '#close_instance_monitors' do
    context 'when instance monitors are running' do
      it 'signals stop and joins threads without closing or killing anything' do
        fake_thread = instance_double(Thread, alive?: true)
        fake_conn   = instance_double('Connection')
        monitor.instance_variable_get(:@instance_monitors)['fake-host']            = fake_thread
        monitor.instance_variable_get(:@instance_monitor_connections)['fake-host'] = fake_conn
        stop = monitor.instance_variable_get(:@instance_monitors_stop)
        allow(fake_thread).to receive(:join) do
          expect(stop).to be_true # the flag is set before waiting
          fake_thread
        end

        allow(fake_thread).to receive(:kill)

        monitor.send(:close_instance_monitors)

        expect(driver_dialect).not_to have_received(:close_connection)
        expect(fake_thread).not_to have_received(:kill)
        expect(monitor.instance_variable_get(:@instance_monitors)).to be_empty
      end

      it 'kills a thread that does not finish in time and closes the writer connection once it has exited' do
        stub_const("#{described_class}::INSTANCE_MONITOR_JOIN_TIMEOUT_SEC", 0.05)
        stub_const("#{described_class}::STRAGGLER_KILL_JOIN_TIMEOUT_SEC", 0.05)
        stuck = instance_double(Thread)
        joins = 0
        allow(stuck).to receive(:join) { (joins += 1) == 1 ? nil : stuck } # exits after the kill
        allow(stuck).to receive(:kill)
        writer_conn = instance_double('Connection')
        monitor.instance_variable_get(:@instance_monitors)['stuck-host'] = stuck
        monitor.instance_variable_get(:@instance_monitors_writer_conn).set(writer_conn, close_old: false)

        monitor.send(:close_instance_monitors)

        expect(stuck).to have_received(:kill).once
        expect(driver_dialect).to have_received(:close_connection).with(writer_conn).once
      end

      it 'closes the writer connection even when a killed thread has not exited' do
        stub_const("#{described_class}::INSTANCE_MONITOR_JOIN_TIMEOUT_SEC", 0.05)
        stub_const("#{described_class}::STRAGGLER_KILL_JOIN_TIMEOUT_SEC", 0.05)
        stuck = instance_double(Thread, kill: nil, join: nil)
        writer_conn = instance_double('Connection')
        monitor.instance_variable_get(:@instance_monitors)['stuck-host'] = stuck
        monitor.instance_variable_get(:@instance_monitors_writer_conn).set(writer_conn, close_old: false)

        monitor.send(:close_instance_monitors)

        expect(driver_dialect).to have_received(:close_connection).with(writer_conn).once
        expect(monitor.instance_variable_get(:@instance_monitors_writer_conn).get).to be_nil
      end

      it 'closes the unclaimed writer connection once all threads have finished' do
        done = instance_double(Thread)
        allow(done).to receive(:join).and_return(done)
        writer_conn = instance_double('Connection')
        monitor.instance_variable_get(:@instance_monitors)['done-host'] = done
        monitor.instance_variable_get(:@instance_monitors_writer_conn).set(writer_conn, close_old: false)

        monitor.send(:close_instance_monitors)

        expect(driver_dialect).to have_received(:close_connection).with(writer_conn).once
      end
    end

    it 'does not let a stopped generation resume when a new generation starts' do
      old_stop = monitor.instance_variable_get(:@instance_monitors_stop)
      monitor.send(:close_instance_monitors)
      monitor.send(:reset_instance_monitors_stop_flag)

      expect(old_stop).to be_true
      expect(monitor.send(:instance_monitors_stopped?)).to be(false)
    end

    it 'zeroes the stable start time' do
      monitor.instance_variable_set(:@stable_start_time, 123.0)

      monitor.send(:close_instance_monitors)

      expect(monitor.instance_variable_get(:@stable_start_time)).to eq(0)
    end
  end

  describe 'stale instance monitor generations' do
    let(:stop) { Concurrent::AtomicBoolean.new(false) }

    it 'records a finished cycle for a running generation' do
      monitor.send(:record_cycle_complete, reader_host, stop)

      expect(monitor.instance_variable_get(:@completed_one_cycle)[reader_host.id]).to be(true)
    end

    it 'does not write into the maps once the generation is stopped' do
      stop.make_true

      monitor.send(:record_cycle_complete, reader_host, stop)
      monitor.send(:record_cycle_complete, reader_host, stop, keep_topology: true)

      expect(monitor.instance_variable_get(:@completed_one_cycle)).to be_empty
    end

    it 'does not store a topology from a stopped generation' do
      stop.make_true
      allow(topology_utils).to receive(:query_topology).and_return(topology)

      monitor.send(:reader_fetch_topology, instance_double('Connection'), reader_host, false, stop)

      expect(monitor.instance_variable_get(:@instance_monitor_topologies)).to be_empty
      expect(monitor.instance_variable_get(:@latest_topology)).to be_nil
    end
  end

  describe '#abandon_connections' do
    it 'abandons each registered instance monitor connection once and empties the registry' do
      allow(driver_dialect).to receive(:abandon_connection)
      conn = instance_double('Connection')
      registry = monitor.instance_variable_get(:@instance_monitor_connections)
      registry['reader-1'] = conn

      monitor.abandon_connections
      monitor.abandon_connections

      expect(driver_dialect).to have_received(:abandon_connection).with(conn).once
      expect(registry).to be_empty
    end
  end

  describe 'writer handoff' do
    it 'wakes force_refresh waiters once the writer is verified, before joining the instance monitors' do
      writer = instance_double('Connection')
      monitor.instance_variable_get(:@instance_monitors_writer_conn).set(writer, close_old: false)
      monitor.instance_variable_set(:@instance_monitors_writer_info, writer_host)
      cv = monitor.instance_variable_get(:@topology_cv)
      verified_at_broadcast = nil
      allow(cv).to receive(:broadcast) { verified_at_broadcast = monitor.instance_variable_get(:@verified_writer) }
      allow(monitor).to receive(:close_instance_monitors)

      expect(monitor.send(:writer_picked_up_from_instance_monitors?)).to be(true)

      expect(cv).to have_received(:broadcast).ordered
      expect(monitor).to have_received(:close_instance_monitors).ordered
      expect(verified_at_broadcast).to be(true)
    end

    it 'does not pick up a writer connection before its host has been published' do
      conn = instance_double('Connection')
      monitor.instance_variable_get(:@instance_monitors_writer_conn).set(conn, close_old: false)

      expect(monitor.send(:writer_picked_up_from_instance_monitors?)).to be(false)
      expect(monitor.instance_variable_get(:@monitoring_connection).get).to be_nil
    end
  end

  describe '#spawn_instance_monitor' do
    it 'does not start a thread once the current generation has been stopped' do
      monitor.send(:close_instance_monitors)
      allow(Thread).to receive(:new).and_call_original

      monitor.send(:spawn_instance_monitor, reader_host)

      expect(Thread).not_to have_received(:new)
      expect(monitor.instance_variable_get(:@instance_monitors)).to be_empty
    end

    it 'does not register a monitor or raise when the thread cannot be created' do
      allow(Thread).to receive(:new).and_raise(ThreadError, 'can\'t create Thread')

      expect { monitor.send(:spawn_instance_monitor, reader_host) }.not_to raise_error
      expect(monitor.instance_variable_get(:@instance_monitors)).to be_empty
    end

    it 'registers the thread it starts so close_instance_monitors joins it' do
      allow(db_dialect).to receive(:host_role).and_return(AwsAdvancedRubyDriverWrapper::Host::HostRole::READER)
      allow(plugin_manager).to receive(:internal_connect).and_raise(StandardError, 'unreachable')
      allow(monitor).to receive(:sleep) { Thread.pass }

      monitor.send(:spawn_instance_monitor, reader_host)
      thread = monitor.instance_variable_get(:@instance_monitors)[reader_host.host]
      expect(thread).to be_a(Thread)

      monitor.send(:close_instance_monitors)

      expect(thread).not_to be_alive
      expect(monitor.instance_variable_get(:@instance_monitors)).to be_empty
    end
  end

  describe '#attempt_host_connection' do
    let(:login_error) { StandardError.new('password authentication failed for user') }

    context 'when internal_connect raises a login error' do
      before do
        allow(plugin_manager).to receive(:internal_connect).and_raise(login_error)
        allow(monitor).to receive(:sleep)
      end

      it 'returns nil instead of re-raising' do
        result = monitor.send(:attempt_host_connection, writer_host, 0, Concurrent::AtomicBoolean.new(false))
        expect(result).to be_nil
      end

      it 'applies backoff sleep before returning' do
        monitor.send(:attempt_host_connection, writer_host, 0, Concurrent::AtomicBoolean.new(false))
        expect(monitor).to have_received(:sleep).at_least(:once)
      end

      it 'skips the backoff once stopped' do
        monitor.send(:attempt_host_connection, writer_host, 0, Concurrent::AtomicBoolean.new(true))
        expect(monitor).not_to have_received(:sleep)
      end
    end
  end

  describe '#check_new_hosts_for_instance_monitors' do
    before { monitor.instance_variable_set(:@latest_topology, [writer_host, reader_host]) }

    context 'when a host has a dead monitor thread' do
      let(:dead_thread) { instance_double(Thread, alive?: false) }

      before do
        allow(monitor).to receive(:instance_monitor)
        monitor.instance_variable_get(:@instance_monitors)[writer_host.host] = dead_thread
      end

      it 'replaces the dead entry with a new monitor thread' do
        monitor.send(:check_new_hosts_for_instance_monitors)
        new_thread = monitor.instance_variable_get(:@instance_monitors)[writer_host.host]
        expect(new_thread).not_to eq(dead_thread)
        expect(new_thread).to be_a(Thread)
      end
    end

    context 'when a host has an alive monitor thread' do
      let(:alive_thread) { instance_double(Thread, alive?: true) }

      before do
        monitor.instance_variable_get(:@instance_monitors)[writer_host.host] = alive_thread
      end

      it 'does not replace the alive thread' do
        monitor.send(:check_new_hosts_for_instance_monitors)
        expect(monitor.instance_variable_get(:@instance_monitors)[writer_host.host]).to eq(alive_thread)
      end
    end
  end
end
