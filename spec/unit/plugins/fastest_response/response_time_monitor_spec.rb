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

require_relative '../../../spec_helper'
require 'concurrent/map'
require 'timeout'
require 'aws_advanced_ruby_driver_wrapper/plugins/fastest_response/response_time_monitor'
require 'aws_advanced_ruby_driver_wrapper/host/fastest_response_selector'
require 'aws_advanced_ruby_driver_wrapper/host/host_info'
require 'aws_advanced_ruby_driver_wrapper/monitoring/monitor_connection'
require 'aws_advanced_ruby_driver_wrapper/monitoring/monitor_state'

RSpec.describe AwsAdvancedRubyDriverWrapper::Plugins::FastestResponse::ResponseTimeMonitor do
  let(:selector) { AwsAdvancedRubyDriverWrapper::Host::FastestResponseSelector }
  let(:monitor_state) { AwsAdvancedRubyDriverWrapper::Monitoring::MonitorState }
  let(:host_info) { AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'reader-1', port: 5432, role: :reader, id: 'reader-1-id') }
  let(:other_host) { AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'reader-2', port: 5432, role: :reader, id: 'reader-2-id') }
  let(:connection) { double('Connection') }
  let(:driver_dialect) { double('DriverDialect', closed?: false, close_connection: nil, abandon_connection: nil, execute: nil) }
  let(:dialect_service) do
    double('DialectService', driver_dialect: driver_dialect).tap do |ds|
      allow(ds).to receive(:with_monitoring_query_timeout) { |_conn, _props, &block| block.call }
    end
  end
  let(:plugin_manager) { double('PluginManager', internal_connect: connection) }
  let(:host_list_provider) { double('HostListProvider', refresh: [host_info, other_host]) }
  let(:host_service) do
    double('HostService', all_hosts: [host_info], host_list_provider:, refresh_host_list: nil)
  end
  let(:monitor_service) { double('MonitorService', run_if_absent: nil, get: nil, remove: nil) }
  let(:telemetry_factory) { double('TelemetryFactory', create_gauge: nil) }
  let(:event_publisher) { double('EventPublisher', subscribe: nil, unsubscribe: nil) }
  let(:service_container) do
    double('ServiceContainer', dialect_service:, plugin_manager:, host_service:, monitor_service:, telemetry_factory:, event_publisher:)
  end
  let(:settings) do
    described_class::Settings.new(interval_sec: 30.0, timeout_sec: 10.0, driver_props: Concurrent::Map.new, wrapper_props: Concurrent::Map.new)
  end
  let(:monitor) { described_class.new(service_container, 'cluster-1', settings) }

  before { selector.clear_cache }
  after { selector.clear_cache }

  describe '.ensure_monitor' do
    let(:running_monitor) { double('Monitor', state: monitor_state::RUNNING) }
    let(:stopped_monitor) { double('Monitor', state: monitor_state::STOPPED) }

    context 'when no monitor exists for the cluster' do
      it 'creates one under the cluster id' do
        allow(monitor_service).to receive(:run_if_absent).and_return(running_monitor)

        described_class.ensure_monitor(service_container, 'cluster-1', settings)

        expect(monitor_service).to have_received(:run_if_absent).with(described_class::MONITOR_TYPE, 'cluster-1', service_container)
      end
    end

    context 'when the registered monitor is running' do
      it 'returns it and removes nothing' do
        allow(monitor_service).to receive(:run_if_absent).and_return(running_monitor)

        result = described_class.ensure_monitor(service_container, 'cluster-1', settings)

        expect(result).to equal(running_monitor)
        expect(monitor_service).not_to have_received(:remove)
      end
    end

    context 'when the registered monitor has stopped' do
      it 'removes it and starts a replacement' do
        allow(monitor_service).to receive(:run_if_absent).and_return(stopped_monitor, running_monitor)
        allow(monitor_service).to receive(:get).and_return(stopped_monitor)

        result = described_class.ensure_monitor(service_container, 'cluster-1', settings)

        expect(monitor_service).to have_received(:remove).with(described_class::MONITOR_TYPE, 'cluster-1')
        expect(result).to equal(running_monitor)
      end
    end

    context 'when the registered monitor has failed' do
      it 'replaces it' do
        failed_monitor = double('Monitor', state: monitor_state::ERROR)
        allow(monitor_service).to receive(:run_if_absent).and_return(failed_monitor, running_monitor)
        allow(monitor_service).to receive(:get).and_return(failed_monitor)

        described_class.ensure_monitor(service_container, 'cluster-1', settings)

        expect(monitor_service).to have_received(:remove).with(described_class::MONITOR_TYPE, 'cluster-1')
      end
    end

    context 'when another thread has already replaced the stopped monitor' do
      it 'keeps the replacement instead of removing it' do
        allow(monitor_service).to receive(:run_if_absent).and_return(stopped_monitor, running_monitor)
        allow(monitor_service).to receive(:get).and_return(running_monitor)

        result = described_class.ensure_monitor(service_container, 'cluster-1', settings)

        expect(monitor_service).not_to have_received(:remove)
        expect(result).to equal(running_monitor)
      end
    end
  end

  describe '#measure' do
    # Probe durations of 2, 4, 2, 4 and 3 ms, a mean of 3.0 ms.
    before do
      allow(monitor).to receive(:monotonic_time).and_return(0.000, 0.002, 0.010, 0.014, 0.020, 0.022, 0.030, 0.034, 0.040, 0.043)
    end

    context 'when all five probes succeed' do
      it 'returns the mean response time in milliseconds' do
        expect(monitor.send(:measure, host_info)).to be_within(0.001).of(3.0)
      end

      it 'sends five probes' do
        monitor.send(:measure, host_info)

        expect(driver_dialect).to have_received(:execute).with(connection, 'SELECT 1').exactly(5).times
      end

      it "opens the monitoring connection with a copy of the monitor's driver props and a non-initial flag" do
        settings.driver_props[:marker] = 'frt'

        monitor.send(:measure, host_info)

        expect(plugin_manager).to have_received(:internal_connect) do |host, driver_props, wrapper_props, initial|
          expect([host, driver_props[:marker], wrapper_props, initial]).to eq([host_info, 'frt', settings.wrapper_props, false])
          expect(driver_props).not_to equal(settings.driver_props)
        end
      end
    end

    context 'when a probe raises' do
      before { allow(driver_dialect).to receive(:execute).and_raise(StandardError, 'boom') }

      it 'returns nil' do
        expect(monitor.send(:measure, host_info)).to be_nil
      end

      it 'closes and forgets the monitoring connection' do
        monitor.send(:measure, host_info)

        expect(driver_dialect).to have_received(:close_connection).with(connection)
        expect(monitor.instance_variable_get(:@connections).key?('reader-1:5432/')).to be(false)
      end
    end

    context 'when the connection cannot be opened' do
      it 'returns nil without raising' do
        allow(plugin_manager).to receive(:internal_connect).and_raise(StandardError, 'refused')

        expect(monitor.send(:measure, host_info)).to be_nil
      end
    end

    context 'when the monitoring connection is still open on the next cycle' do
      it 'reuses it' do
        2.times { monitor.send(:measure, host_info) }

        expect(plugin_manager).to have_received(:internal_connect).once
      end
    end

    context 'when the existing connection has been closed' do
      it 'opens a replacement connection' do
        allow(driver_dialect).to receive(:closed?).and_return(true)

        2.times { monitor.send(:measure, host_info) }

        expect(plugin_manager).to have_received(:internal_connect).twice
      end
    end

    context 'when the monitor is stopped before the measurement starts' do
      it 'returns nil without connecting or probing' do
        monitor.stop

        expect(monitor.send(:measure, host_info)).to be_nil
        expect(plugin_manager).not_to have_received(:internal_connect)
        expect(driver_dialect).not_to have_received(:execute)
      end
    end

    context 'when the monitor is stopped between probes' do
      it 'returns nil without sending the remaining probes' do
        allow(driver_dialect).to receive(:execute) { monitor.stop }

        expect(monitor.send(:measure, host_info)).to be_nil
        expect(driver_dialect).to have_received(:execute).once
      end
    end
  end

  describe '#deadline_sec' do
    it 'covers opening the connection and every probe taking the whole timeout' do
      expect(monitor.send(:deadline_sec)).to eq(62.0)
    end

    it 'uses the driver dialect default when the timeout is 0' do
      zero = described_class::Settings.new(interval_sec: 30.0, timeout_sec: 0.0, driver_props: Concurrent::Map.new, wrapper_props: Concurrent::Map.new)

      expect(described_class.new(service_container, 'cluster-1', zero).send(:deadline_sec))
        .to eq(((described_class::NUM_OF_MEASURES + 1) * 5.0) + 2.0)
    end
  end

  # Starts a cycle and waits for the measurements it started to finish.
  def run_cycle(subject_monitor, hosts)
    subject_monitor.send(:track_hosts, hosts)
    subject_monitor.send(:measure_all, hosts)
    subject_monitor.instance_variable_get(:@pending).each_value { |pending| pending.future.wait(5) }
  end

  # Starts a measurement of +host+ that has opened its connection and then waits until +gate+ is fed.
  def start_held_measurement(subject_monitor, host, gate)
    opened = Queue.new
    allow(subject_monitor).to receive(:measure) do |measured|
      subject_monitor.send(:open_connection, measured)
      opened << :opened
      gate.pop
    end
    subject_monitor.send(:measure_all, [host])
    expect(opened.pop(timeout: 5)).to eq(:opened)
  end

  describe '#measure_all' do
    let(:means) { { 'reader-1' => 3.0, 'reader-2' => 7.5 } }

    before { allow(monitor).to receive(:measure) { |host| means[host.host] } }

    context 'when every host is measured' do
      it 'records each mean with this monitor as owner, valid for three intervals' do
        allow(selector).to receive(:record).and_call_original

        run_cycle(monitor, [host_info, other_host])

        expect(selector).to have_received(:record).with('reader-1:5432/', 3.0, ttl_sec: 90.0, owner: monitor)
        expect(selector).to have_received(:record).with('reader-2:5432/', 7.5, ttl_sec: 90.0, owner: monitor)
      end
    end

    context 'when one host is slow' do
      it 'publishes the others without waiting for it' do
        gate = Queue.new
        allow(monitor).to receive(:measure) { |host| host.host == 'reader-2' ? gate.pop : 3.0 }

        monitor.send(:track_hosts, [host_info, other_host])
        Timeout.timeout(5) { monitor.send(:measure_all, [host_info, other_host]) } # returns although reader-2 is blocked
        monitor.instance_variable_get(:@pending)['reader-1:5432/'].future.wait(5)

        expect([selector.response_time_ms('reader-1:5432/'), selector.response_time_ms('reader-2:5432/')]).to eq([3.0, nil])
        gate << 9.0
        monitor.instance_variable_get(:@pending)['reader-2:5432/'].future.wait(5)
        expect(selector.response_time_ms('reader-2:5432/')).to eq(9.0)
      end
    end

    context 'when a host could not be measured' do
      it 'removes its measurement and keeps the others' do
        selector.record('reader-1:5432/', 1.0, ttl_sec: 60, owner: monitor)
        means['reader-1'] = nil

        run_cycle(monitor, [host_info, other_host])

        expect([selector.response_time_ms('reader-1:5432/'), selector.response_time_ms('reader-2:5432/')]).to eq([nil, 7.5])
      end
    end

    context 'when a replacement monitor has published a measurement since' do
      it "does not remove the replacement monitor's measurement" do
        selector.record('reader-1:5432/', 2.0, ttl_sec: 60, owner: Object.new)
        means['reader-1'] = nil

        run_cycle(monitor, [host_info, other_host])

        expect(selector.response_time_ms('reader-1:5432/')).to eq(2.0)
      end
    end

    context 'when the previous measurement of a host is still running' do
      it 'does not start another one for it' do
        gate = Queue.new
        allow(monitor).to receive(:measure) { |_host| gate.pop }
        monitor.send(:track_hosts, [host_info])

        2.times { monitor.send(:measure_all, [host_info]) }
        gate << 1.0
        monitor.instance_variable_get(:@pending)['reader-1:5432/'].future.wait(5)

        expect(monitor).to have_received(:measure).once
      end
    end

    context 'when the host left the cluster while it was being measured' do
      it 'leaves no measurement behind' do
        gate = Queue.new
        allow(monitor).to receive(:measure) { |_host| gate.pop }
        monitor.send(:track_hosts, [host_info])
        monitor.send(:measure_all, [host_info])

        monitor.send(:track_hosts, [other_host])
        gate << 1.0
        monitor.instance_variable_get(:@pending)['reader-1:5432/'].future.wait(5)

        expect(selector.response_time_ms('reader-1:5432/')).to be_nil
      end
    end

    context 'when the monitor stopped while a host was being measured' do
      it 'leaves no measurement behind' do
        gate = Queue.new
        allow(monitor).to receive(:measure) { |_host| gate.pop }
        monitor.send(:track_hosts, [host_info])
        monitor.send(:measure_all, [host_info])

        monitor.stop
        gate << 1.0
        monitor.instance_variable_get(:@pending)['reader-1:5432/'].future.wait(5)

        expect(selector.response_time_ms('reader-1:5432/')).to be_nil
      end
    end

    context 'when the monitor stopped before a measurement opened its connection' do
      it 'opens no connection and publishes nothing' do
        gate = Queue.new
        allow(monitor).to receive(:measure).and_wrap_original do |original, host|
          gate.pop
          original.call(host)
        end
        monitor.send(:track_hosts, [host_info])
        monitor.send(:measure_all, [host_info])

        monitor.stop
        gate << :go
        monitor.instance_variable_get(:@pending)['reader-1:5432/'].future.wait(5)

        expect(plugin_manager).not_to have_received(:internal_connect)
        expect(selector.response_time_ms('reader-1:5432/')).to be_nil
      end

      it 'closes the connection it had opened when the measurement ends' do
        gate = Queue.new
        monitor.send(:track_hosts, [host_info])
        start_held_measurement(monitor, host_info, gate)

        monitor.instance_variable_get(:@closed).make_true
        gate << 1.0
        monitor.instance_variable_get(:@pending)['reader-1:5432/'].future.wait(5)

        expect(driver_dialect).to have_received(:close_connection).with(connection)
        expect(monitor.instance_variable_get(:@connections).key?('reader-1:5432/')).to be(false)
      end
    end

    context 'when a measurement outlasts its deadline' do
      it 'drops the connection reference without abandoning it, and removes the measurement' do
        gate = Queue.new
        allow(monitor).to receive(:measure) { |_host| gate.pop }
        holder = AwsAdvancedRubyDriverWrapper::Monitoring::MonitorConnection.new(driver_dialect).tap { |h| h.set(connection) }
        monitor.instance_variable_get(:@connections)['reader-1:5432/'] = holder
        selector.record('reader-1:5432/', 1.0, ttl_sec: 60, owner: monitor)
        monitor.send(:track_hosts, [host_info])
        monitor.send(:measure_all, [host_info])
        allow(monitor).to receive(:monotonic_time).and_return(Process.clock_gettime(Process::CLOCK_MONOTONIC) + 100)

        2.times { monitor.send(:measure_all, [host_info]) }

        expect(driver_dialect).not_to have_received(:abandon_connection)
        expect(monitor.instance_variable_get(:@connections).key?('reader-1:5432/')).to be(false)
        expect(selector.response_time_ms('reader-1:5432/')).to be_nil
        gate << 1.0
      end
    end

    context 'when the running measurement of a host has lasted about an interval' do
      let(:gate) { Queue.new }
      let(:started_at) { Process.clock_gettime(Process::CLOCK_MONOTONIC) }

      before do
        allow(monitor).to receive(:measure) { |_host| gate.pop }
        selector.record('reader-1:5432/', 1.0, ttl_sec: 600, owner: monitor)
        monitor.send(:track_hosts, [host_info])
        monitor.send(:measure_all, [host_info])
      end

      after { gate << 2.0 }

      it 'keeps ranking the host on its last measurement until it has run longer than the interval' do
        allow(monitor).to receive(:monotonic_time).and_return(started_at + 29)

        monitor.send(:measure_all, [host_info])

        expect(selector.response_time_ms('reader-1:5432/')).to eq(1.0)
      end

      it 'stops ranking the host on its last measurement once it has run longer than the interval' do
        allow(monitor).to receive(:monotonic_time).and_return(started_at + 31)

        monitor.send(:measure_all, [host_info])

        expect(selector.response_time_ms('reader-1:5432/')).to be_nil
      end
    end

    context 'when the measurement interval is very short' do
      it 'does not drop a measurement on every cycle, only after the minimum staleness' do
        short = described_class::Settings.new(interval_sec: 0.1, timeout_sec: 10.0, driver_props: Concurrent::Map.new, wrapper_props: Concurrent::Map.new)
        short_monitor = described_class.new(service_container, 'cluster-1', short)
        gate = Queue.new
        allow(short_monitor).to receive(:measure) { |_host| gate.pop }
        selector.record('reader-1:5432/', 1.0, ttl_sec: 600, owner: short_monitor)
        short_monitor.send(:track_hosts, [host_info])
        short_monitor.send(:measure_all, [host_info])
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

        allow(short_monitor).to receive(:monotonic_time).and_return(now + 5)
        short_monitor.send(:measure_all, [host_info])
        kept = selector.response_time_ms('reader-1:5432/')
        allow(short_monitor).to receive(:monotonic_time).and_return(now + 11)
        short_monitor.send(:measure_all, [host_info])

        expect([kept, selector.response_time_ms('reader-1:5432/')]).to eq([1.0, nil])
        gate << 2.0
      end
    end

    context 'when a measurement that was given up on returns late' do
      it 'stops probing and publishes nothing' do
        gate = Queue.new
        allow(monitor).to receive(:measure).and_call_original
        allow(monitor).to receive(:probe) { 1.0 }
        allow(monitor).to receive(:open_connection) do |_host|
          gate.pop
          connection
        end
        monitor.send(:track_hosts, [host_info])
        monitor.send(:measure_all, [host_info])
        allow(monitor).to receive(:monotonic_time).and_return(Process.clock_gettime(Process::CLOCK_MONOTONIC) + 100)
        monitor.send(:measure_all, [host_info])

        gate << :go
        monitor.instance_variable_get(:@pending)['reader-1:5432/'].future.wait(5)

        expect(monitor).not_to have_received(:probe)
        expect(selector.response_time_ms('reader-1:5432/')).to be_nil
      end

      it 'closes the connection it was using, which no one else holds' do
        gate = Queue.new
        allow(monitor).to receive(:measure).and_call_original
        allow(monitor).to receive(:probe) { 1.0 }
        allow(monitor).to receive(:open_connection) do |_host|
          gate.pop
          connection
        end
        monitor.send(:track_hosts, [host_info])
        monitor.send(:measure_all, [host_info])
        allow(monitor).to receive(:monotonic_time).and_return(Process.clock_gettime(Process::CLOCK_MONOTONIC) + 100)
        monitor.send(:measure_all, [host_info])

        gate << :go
        monitor.instance_variable_get(:@pending)['reader-1:5432/'].future.wait(5)

        expect(driver_dialect).to have_received(:close_connection).with(connection).once
      end

      it 'does not fail the measurement when closing it raises' do
        allow(driver_dialect).to receive(:close_connection).and_raise(StandardError, 'already closed')
        monitor.send(:track_hosts, [host_info])
        pending = described_class.const_get(:Pending).new(nil, 0, true)
        monitor.instance_variable_get(:@pending)['reader-1:5432/'] = pending

        expect { monitor.send(:close_abandoned, connection) }.not_to raise_error
      end
    end

    context 'when a measurement that was not given up on ends' do
      it 'leaves its connection open for the next cycle' do
        monitor.send(:track_hosts, [host_info])
        monitor.send(:measure_all, [host_info])
        monitor.instance_variable_get(:@pending)['reader-1:5432/'].future.wait(5)

        expect(driver_dialect).not_to have_received(:close_connection)
      end
    end

    context 'when a measurement is within its deadline' do
      it 'leaves it and its connection alone' do
        gate = Queue.new
        monitor.send(:track_hosts, [host_info])
        start_held_measurement(monitor, host_info, gate)

        monitor.send(:measure_all, [host_info])

        expect(driver_dialect).not_to have_received(:abandon_connection)
        expect(monitor.instance_variable_get(:@connections).key?('reader-1:5432/')).to be(true)
        gate << 1.0
      end
    end

    context 'when the hosts are measured for the first time' do
      it 'registers a response time gauge named after each host id once' do
        2.times { run_cycle(monitor, [host_info, other_host]) }

        expect(telemetry_factory).to have_received(:create_gauge).with('frt.response.time.reader-1-id').once
        expect(telemetry_factory).to have_received(:create_gauge).with('frt.response.time.reader-2-id').once
      end

      it 'reports the recorded response time, or -1 until the host is measured' do
        gauges = {}
        allow(telemetry_factory).to receive(:create_gauge) { |name, &block| gauges[name] = block }
        means['reader-2'] = nil

        run_cycle(monitor, [host_info, other_host])

        expect(gauges.values_at('frt.response.time.reader-1-id', 'frt.response.time.reader-2-id').map(&:call)).to eq([3.0, -1])
      end
    end

    context 'when a host leaves the cluster' do
      it 'stops its gauge from reporting, and registers it again when the host returns' do
        gauge = double('Gauge', :callback= => nil)
        allow(telemetry_factory).to receive(:create_gauge).and_return(gauge)
        run_cycle(monitor, [host_info])

        monitor.send(:track_hosts, [other_host])
        run_cycle(monitor, [host_info])

        expect(gauge).to have_received(:callback=).with(nil).once
        expect(telemetry_factory).to have_received(:create_gauge).with('frt.response.time.reader-1-id').twice
      end

      it 'tolerates a gauge that cannot be cleared' do
        allow(telemetry_factory).to receive(:create_gauge).and_return(Object.new)
        run_cycle(monitor, [host_info])

        expect { monitor.send(:track_hosts, []) }.not_to raise_error
      end
    end
  end

  describe '#track_hosts' do
    context 'when a host has left the topology' do
      before do
        monitor.send(:measure, other_host)
        selector.record('reader-2:5432/', 1.0, ttl_sec: 60, owner: monitor)
        monitor.send(:track_hosts, [host_info])
      end

      it 'closes its monitoring connection' do
        expect(driver_dialect).to have_received(:close_connection).with(connection)
      end

      it 'removes its measurement' do
        expect(selector.response_time_ms('reader-2:5432/')).to be_nil
      end
    end

    context 'when a host has left while its measurement is still running' do
      it 'keeps its connection open until the measurement has ended, then closes it' do
        gate = Queue.new
        monitor.send(:track_hosts, [host_info, other_host])
        start_held_measurement(monitor, other_host, gate)

        monitor.send(:track_hosts, [host_info])
        expect(driver_dialect).not_to have_received(:close_connection)

        gate << 1.0
        monitor.instance_variable_get(:@pending)['reader-2:5432/'].future.wait(5)
        monitor.send(:track_hosts, [host_info])

        expect(driver_dialect).to have_received(:close_connection).with(connection).once
        expect(monitor.instance_variable_get(:@connections).key?('reader-2:5432/')).to be(false)
      end
    end

    context 'when hosts joined and left' do
      it 'makes exactly the current hosts the members' do
        monitor.send(:track_hosts, [host_info, other_host])
        monitor.send(:track_hosts, [other_host])

        expect(monitor.instance_variable_get(:@members).keys).to eq(['reader-2:5432/'])
      end
    end
  end

  describe '#publish' do
    before { monitor.send(:track_hosts, [host_info]) }

    context 'when the host is no longer a member' do
      it 'never makes the measurement visible' do
        allow(selector).to receive(:record).and_call_original

        monitor.send(:publish, other_host, 4.0)

        expect(selector).not_to have_received(:record)
      end
    end

    context 'when the host left between recording and the second check' do
      it 'removes the measurement again' do
        allow(selector).to receive(:record).and_wrap_original do |original, *args, **kwargs|
          original.call(*args, **kwargs)
          monitor.instance_variable_get(:@members).clear
        end

        monitor.send(:publish, host_info, 4.0)

        expect(selector.response_time_ms('reader-1:5432/')).to be_nil
      end
    end
  end

  describe '#current_hosts' do
    let(:third_reader) { AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'reader-3', port: 5432, role: :reader, id: 'reader-3-id') }

    it 'follows the provider as hosts join, although the host service still lists the original hosts' do
      first = monitor.send(:current_hosts)
      allow(host_list_provider).to receive(:refresh).and_return([host_info, other_host, third_reader])

      expect([first.map(&:host), monitor.send(:current_hosts).map(&:host)])
        .to eq([%w[reader-1 reader-2], %w[reader-1 reader-2 reader-3]])
      expect(host_service.all_hosts).to eq([host_info])
    end

    it 'follows a provider that replaced the one the monitor read before' do
      replacement = double('HostListProvider', refresh: [third_reader])
      monitor.send(:current_hosts)
      allow(host_service).to receive(:host_list_provider).and_return(replacement)

      expect(monitor.send(:current_hosts)).to eq([third_reader])
    end

    it 'falls back to the host service only when there is no provider' do
      allow(host_service).to receive(:host_list_provider).and_return(nil)

      expect(monitor.send(:current_hosts)).to eq([host_info])
    end

    it 'returns nil when the host list cannot be read' do
      allow(host_list_provider).to receive(:refresh).and_raise(StandardError, 'boom')

      expect(monitor.send(:current_hosts)).to be_nil
    end
  end

  describe '#idle?' do
    before { allow(selector).to receive(:idle_for_sec).and_return(10_000.0) }

    it 'is true when nothing was used for long enough and no connection is open' do
      expect(monitor.send(:idle?)).to be(true)
    end

    it 'is false while a connection that uses the plugin is open, however long it has been' do
      selector.connection_opened('cluster-1', 1)

      expect(monitor.send(:idle?)).to be(false)
    end

    it 'is false when something was used recently' do
      allow(selector).to receive(:idle_for_sec).and_return(1.0)

      expect(monitor.send(:idle?)).to be(false)
    end
  end

  describe '#keep_registered' do
    it "renews the monitor's registration in the monitor service" do
      allow(monitor_service).to receive(:get)

      monitor.send(:keep_registered)

      expect(monitor_service).to have_received(:get).with(described_class::MONITOR_TYPE, 'cluster-1')
    end
  end

  describe '#monitor' do
    before do
      allow(monitor).to receive(:wait_for_next_cycle)
      allow(monitor).to receive(:measure_all) { monitor.stop }
      allow(selector).to receive(:idle_for_sec).and_return(1.0)
    end

    context 'when the strategy was used recently' do
      it "measures every host of the provider's topology once per cycle, leaving the connection's own host list alone" do
        monitor.send(:monitor)

        expect(host_list_provider).to have_received(:refresh).once
        expect(monitor).to have_received(:measure_all).with([host_info, other_host], full: true).once
        expect(host_service).not_to have_received(:refresh_host_list)
      end
    end

    context 'when the host service has no host list provider' do
      it 'measures the hosts the host service already lists' do
        allow(host_service).to receive(:host_list_provider).and_return(nil)

        monitor.send(:monitor)

        expect(monitor).to have_received(:measure_all).with([host_info], full: true).once
      end
    end

    context 'when the host list is empty' do
      it 'measures nothing and keeps running' do
        allow(host_list_provider).to receive(:refresh).and_return([])
        cycles = 0
        allow(monitor).to receive(:wait_for_next_cycle) { monitor.stop if (cycles += 1) == 2 }

        monitor.send(:monitor)

        expect(cycles).to eq(2)
        expect(monitor).not_to have_received(:measure_all)
      end
    end

    context 'when reading the host list raises' do
      it 'skips the cycle: measures nothing and does not release hosts' do
        allow(host_list_provider).to receive(:refresh).and_raise(StandardError, 'boom')
        allow(monitor).to receive(:wait_for_next_cycle) { monitor.stop }
        allow(monitor).to receive(:track_hosts)

        monitor.send(:monitor)

        expect(monitor).not_to have_received(:measure_all)
        expect(monitor).not_to have_received(:track_hosts)
      end
    end

    context 'when nothing has used the strategy for ten minutes' do
      it 'exits without measuring' do
        allow(selector).to receive(:idle_for_sec).and_return(601.0)

        monitor.send(:monitor)

        expect(monitor).not_to have_received(:measure_all)
      end
    end

    context 'with an interval longer than five minutes and ten minutes of inactivity' do
      it 'keeps running because the idle limit is twice the interval' do
        long = described_class::Settings.new(interval_sec: 900.0, timeout_sec: 10.0, driver_props: Concurrent::Map.new, wrapper_props: Concurrent::Map.new)
        long_monitor = described_class.new(service_container, 'cluster-1', long)
        allow(long_monitor).to receive(:measure_all) { long_monitor.stop }
        allow(long_monitor).to receive(:wait_for_next_cycle)
        allow(selector).to receive(:idle_for_sec).and_return(1000.0)

        long_monitor.send(:monitor)

        expect(long_monitor).to have_received(:measure_all).once
      end
    end

    context 'when the monitor exits' do
      it 'removes only the measurements it recorded' do
        selector.record('reader-1:5432/', 1.0, ttl_sec: 60, owner: monitor)
        selector.record('reader-2:5432/', 2.0, ttl_sec: 60, owner: Object.new)

        monitor.send(:monitor)

        expect([selector.response_time_ms('reader-1:5432/'), selector.response_time_ms('reader-2:5432/')]).to eq([nil, 2.0])
      end

      it 'closes its monitoring connections' do
        monitor.send(:measure, host_info)

        monitor.send(:monitor)

        expect(driver_dialect).to have_received(:close_connection).with(connection)
      end

      it 'stops the gauges of every host from reporting' do
        gauge = double('Gauge', :callback= => nil)
        allow(telemetry_factory).to receive(:create_gauge).and_return(gauge)
        allow(monitor).to receive(:measure_all).and_wrap_original do |original, hosts|
          original.call(hosts)
          monitor.stop
        end
        allow(monitor).to receive(:measure).and_return(1.0)

        monitor.send(:monitor)

        expect(gauge).to have_received(:callback=).with(nil).twice
      end
    end

    context 'when it runs' do
      let(:events) do
        Set[AwsAdvancedRubyDriverWrapper::Utils::Events::HostListChangedEvent, AwsAdvancedRubyDriverWrapper::Utils::Events::MonitorResetEvent]
      end

      it 'listens for host list changes and monitor resets while it runs and stops listening when it exits' do
        monitor.send(:monitor)

        expect(event_publisher).to have_received(:subscribe).with(monitor, events).ordered
        expect(event_publisher).to have_received(:unsubscribe).with(monitor, events).ordered
      end
    end
  end

  describe '#process_event and #wait_for_next_cycle' do
    let(:event_class) { AwsAdvancedRubyDriverWrapper::Utils::Events::HostListChangedEvent }
    let(:long_settings) do
      described_class::Settings.new(interval_sec: 60.0, timeout_sec: 10.0, driver_props: Concurrent::Map.new, wrapper_props: Concurrent::Map.new)
    end
    let(:long_monitor) { described_class.new(service_container, 'cluster-1', long_settings) }

    def elapsed_sec
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      yield
      Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    end

    context 'when the host list of its cluster changed' do
      it 'ends the wait for the next cycle early' do
        waiter = Thread.new { elapsed_sec { long_monitor.send(:wait_for_next_cycle) } }
        Thread.pass until waiter.status == 'sleep'

        long_monitor.process_event(event_class.new(cluster_id: 'cluster-1'))

        expect(waiter.value).to be < 5.0
      end

      it 'does not wait at all when the change arrived while a cycle was still running' do
        long_monitor.process_event(event_class.new(cluster_id: 'cluster-1'))

        expect(elapsed_sec { long_monitor.send(:wait_for_next_cycle) }).to be < 1.0
      end

      it 'clears the wake-up request once it has been used' do
        long_monitor.process_event(event_class.new(cluster_id: 'cluster-1'))
        long_monitor.send(:wait_for_next_cycle)

        expect(long_monitor.instance_variable_get(:@wake_requested)).to be(false)
      end
    end

    context 'when the host list of another cluster changed' do
      it 'does not request a wake-up' do
        long_monitor.process_event(event_class.new(cluster_id: 'cluster-2'))

        expect(long_monitor.instance_variable_get(:@wake_requested)).to be(false)
      end
    end

    context 'when the monitor is stopped' do
      it 'ends the wait for the next cycle' do
        waiter = Thread.new { elapsed_sec { long_monitor.send(:wait_for_next_cycle) } }
        Thread.pass until waiter.status == 'sleep'

        long_monitor.stop

        expect(waiter.value).to be < 5.0
      end
    end
  end

  describe 'an early cycle' do
    before do
      allow(monitor).to receive(:measure).and_return(1.0)
      monitor.send(:track_hosts, [host_info])
      monitor.send(:measure_all, [host_info])
      monitor.instance_variable_get(:@pending).each_value { |pending| pending.future.wait(5) }
    end

    context 'when a host has not been measured before' do
      it 'measures only that host' do
        measured = []
        allow(monitor).to receive(:measure) do |host|
          measured << host.host
          1.0
        end
        monitor.send(:track_hosts, [host_info, other_host])

        monitor.send(:measure_all, [host_info, other_host], full: false)
        monitor.instance_variable_get(:@pending).each_value { |pending| pending.future.wait(5) }

        expect(measured).to eq(['reader-2'])
      end
    end

    context 'when every host has been measured before' do
      it 'measures nothing, however often it runs' do
        3.times { monitor.send(:measure_all, [host_info], full: false) }

        expect(monitor).to have_received(:measure).once
      end
    end

    context 'when a host that has been measured before failed to measure' do
      it 'is not measured again until the next full cycle' do
        allow(monitor).to receive(:measure).and_return(nil)
        monitor.send(:measure_all, [host_info], full: true)
        monitor.instance_variable_get(:@pending).each_value { |pending| pending.future.wait(5) }
        monitor.send(:measure_all, [host_info], full: false)

        expect(monitor).to have_received(:measure).twice
      end
    end

    context 'when a full cycle follows' do
      it 'measures every host' do
        monitor.send(:measure_all, [host_info], full: true)
        monitor.instance_variable_get(:@pending).each_value { |pending| pending.future.wait(5) }

        expect(monitor).to have_received(:measure).twice
      end
    end

    context 'when a host left and came back' do
      it 'is measured again as a new host' do
        monitor.send(:track_hosts, [other_host])
        monitor.send(:track_hosts, [host_info, other_host])
        monitor.send(:measure_all, [host_info], full: false)
        monitor.instance_variable_get(:@pending).each_value { |pending| pending.future.wait(5) }

        expect(monitor).to have_received(:measure).twice
      end
    end
  end

  describe '#full_cycle_due?' do
    it 'is true for the first cycle, false until the interval has passed, then true again' do
      times = [100.0, 110.0, 129.9, 130.0]
      allow(monitor).to receive(:monotonic_time) { times.shift }

      expect(Array.new(4) { monitor.send(:full_cycle_due?) }).to eq([true, false, false, true])
    end
  end

  describe 'a monitor reset' do
    let(:reset_event_class) { AwsAdvancedRubyDriverWrapper::Utils::Events::MonitorResetEvent }

    def reset_event(cluster_id: 'cluster-1', endpoints: Set['reader-1'])
      reset_event_class.new(cluster_id:, endpoints:)
    end

    before do
      monitor.send(:track_hosts, [host_info, other_host])
      monitor.send(:measure, host_info)
      monitor.send(:measure, other_host)
      selector.record('reader-1:5432/', 1.0, ttl_sec: 60, owner: monitor)
      selector.record('reader-2:5432/', 2.0, ttl_sec: 60, owner: monitor)
    end

    context 'when the event names a monitored host' do
      before do
        monitor.process_event(reset_event)
        monitor.send(:apply_resets)
      end

      it 'closes that host\'s connection and removes its measurement' do
        expect(driver_dialect).to have_received(:close_connection).with(connection).once
        expect(monitor.instance_variable_get(:@connections).key?('reader-1:5432/')).to be(false)
        expect(selector.response_time_ms('reader-1:5432/')).to be_nil
      end

      it 'leaves the other hosts alone' do
        expect(monitor.instance_variable_get(:@connections).key?('reader-2:5432/')).to be(true)
        expect(selector.response_time_ms('reader-2:5432/')).to eq(2.0)
      end

      it 'requests a new cycle so that the host is measured again' do
        expect(monitor.instance_variable_get(:@wake_requested)).to be(true)
      end
    end

    context 'when the endpoints differ from the host name only in case' do
      it 'still resets the host' do
        monitor.process_event(reset_event(endpoints: Set['READER-1']))
        monitor.send(:apply_resets)

        expect(selector.response_time_ms('reader-1:5432/')).to be_nil
      end
    end

    context 'when the event is for another cluster' do
      it 'changes nothing' do
        monitor.process_event(reset_event(cluster_id: 'cluster-2'))
        monitor.send(:apply_resets)

        expect(monitor.instance_variable_get(:@wake_requested)).to be(false)
        expect(selector.response_time_ms('reader-1:5432/')).to eq(1.0)
      end
    end

    context 'when the event names no monitored host' do
      it 'changes nothing' do
        monitor.process_event(reset_event(endpoints: Set['unknown-host']))
        monitor.send(:apply_resets)

        expect(driver_dialect).not_to have_received(:close_connection)
        expect(selector.response_time_ms('reader-1:5432/')).to eq(1.0)
      end
    end

    context 'when the host is being measured' do
      it 'resets it in a later cycle, once the measurement has ended' do
        gate = Queue.new
        start_held_measurement(monitor, host_info, gate)

        monitor.process_event(reset_event)
        monitor.send(:apply_resets)
        expect(driver_dialect).not_to have_received(:close_connection)

        gate << 1.0
        monitor.instance_variable_get(:@pending)['reader-1:5432/'].future.wait(5)
        monitor.send(:apply_resets)

        expect(monitor.instance_variable_get(:@connections).key?('reader-1:5432/')).to be(false)
      end
    end
  end

  describe '#close and #abandon_connections' do
    before { monitor.send(:measure, host_info) }

    context 'when a monitoring connection is open' do
      it 'closes it on close' do
        monitor.close

        expect(driver_dialect).to have_received(:close_connection).with(connection)
      end

      it 'abandons it without closing on abandon_connections' do
        monitor.abandon_connections

        expect(driver_dialect).to have_received(:abandon_connection).with(connection)
        expect(driver_dialect).not_to have_received(:close_connection)
      end
    end

    context 'when a measurement of the host is still running' do
      let(:gate) { Queue.new }

      before do
        monitor.send(:track_hosts, [host_info])
        start_held_measurement(monitor, host_info, gate)
      end

      after { gate << 1.0 }

      it 'does not close its connection on close' do
        monitor.close

        expect(driver_dialect).not_to have_received(:close_connection)
        expect(monitor.instance_variable_get(:@connections).key?('reader-1:5432/')).to be(true)
      end

      it 'has the measurement close it when it ends, if the monitor has been retired by then' do
        monitor.close
        monitor.instance_variable_get(:@closed).make_true
        gate << 1.0
        monitor.instance_variable_get(:@pending)['reader-1:5432/'].future.wait(5)

        expect(driver_dialect).to have_received(:close_connection).with(connection).once
        expect(monitor.instance_variable_get(:@connections).key?('reader-1:5432/')).to be(false)
      end
    end

    context 'when the measurement of the host has ended' do
      it 'closes its connection on close' do
        gate = Queue.new
        monitor.send(:track_hosts, [host_info])
        start_held_measurement(monitor, host_info, gate)
        gate << 1.0
        monitor.instance_variable_get(:@pending)['reader-1:5432/'].future.wait(5)

        monitor.close

        expect(driver_dialect).to have_received(:close_connection).with(connection).once
      end
    end
  end
end
