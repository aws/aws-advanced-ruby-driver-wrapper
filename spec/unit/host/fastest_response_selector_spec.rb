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
require 'concurrent/map'
require 'aws_advanced_ruby_driver_wrapper/host/fastest_response_selector'
require 'aws_advanced_ruby_driver_wrapper/host/host_info'
require 'aws_advanced_ruby_driver_wrapper/host/host_role'
require 'aws_advanced_ruby_driver_wrapper/host/host_availability'

RSpec.describe AwsAdvancedRubyDriverWrapper::Host::FastestResponseSelector do
  let(:host_info_class) { AwsAdvancedRubyDriverWrapper::Host::HostInfo }
  let(:host_role) { AwsAdvancedRubyDriverWrapper::Host::HostRole }
  let(:host_availability) { AwsAdvancedRubyDriverWrapper::Host::HostAvailability }
  let(:selector) { described_class.new }
  let(:writer) { host_info_class.new(host: 'writer-host', port: 5432, role: host_role::WRITER) }
  let(:reader1) { host_info_class.new(host: 'reader-host-1', port: 5432, role: host_role::READER) }
  let(:reader2) { host_info_class.new(host: 'reader-host-2', port: 5432, role: host_role::READER) }
  let(:reader3) { host_info_class.new(host: 'reader-host-3', port: 5432, role: host_role::READER) }
  let(:unavailable_reader) do
    host_info_class.new(host: 'down-reader', port: 5432, role: host_role::READER, availability: host_availability::UNAVAILABLE)
  end

  before { described_class.clear_cache }
  after { described_class.clear_cache }

  describe '#select_host' do
    context 'when one reader has the lowest response time' do
      it 'returns that reader' do
        described_class.record('reader-host-1', 9.0, ttl_sec: 60)
        described_class.record('reader-host-2', 2.5, ttl_sec: 60)
        described_class.record('reader-host-3', 4.0, ttl_sec: 60)

        result = selector.select_host([reader1, reader2, reader3], host_role::READER)

        expect(result).to eq(reader2)
      end
    end

    context 'when the response times differ by less than a millisecond' do
      it 'returns the faster host' do
        described_class.record('reader-host-1', 0.40, ttl_sec: 60)
        described_class.record('reader-host-2', 0.25, ttl_sec: 60)

        result = selector.select_host([reader1, reader2], host_role::READER)

        expect(result).to eq(reader2)
      end
    end

    context 'with some hosts unmeasured' do
      it 'prefers a measured host over unmeasured ones' do
        described_class.record('reader-host-3', 500.0, ttl_sec: 60)

        result = selector.select_host([reader1, reader2, reader3], host_role::READER)

        expect(result).to eq(reader3)
      end
    end

    context 'when no host has been measured yet' do
      it 'returns a random eligible host' do
        results = Array.new(60) { selector.select_host([reader1, reader2, reader3], host_role::READER) }

        expect(results.uniq).to match_array([reader1, reader2, reader3])
      end
    end

    context 'with exactly tied response times' do
      it 'chooses between the tied hosts at random' do
        described_class.record('reader-host-1', 3.0, ttl_sec: 60)
        described_class.record('reader-host-2', 3.0, ttl_sec: 60)
        described_class.record('reader-host-3', 9.0, ttl_sec: 60)

        results = Array.new(60) { selector.select_host([reader1, reader2, reader3], host_role::READER) }

        expect(results.uniq).to match_array([reader1, reader2])
      end
    end

    context 'with a measurement that has expired' do
      it 'ignores the stale measurement' do
        described_class.record('reader-host-1', 1.0, ttl_sec: -1) # already expired
        described_class.record('reader-host-2', 50.0, ttl_sec: 60)

        result = selector.select_host([reader1, reader2], host_role::READER)

        expect(result).to eq(reader2)
      end
    end

    context 'when the fastest host is unavailable' do
      it 'skips it and returns the fastest available host' do
        described_class.record('down-reader', 0.1, ttl_sec: 60)
        described_class.record('reader-host-1', 8.0, ttl_sec: 60)

        result = selector.select_host([unavailable_reader, reader1], host_role::READER)

        expect(result).to eq(reader1)
      end
    end

    context 'when filtering by writer role' do
      it 'returns only a host with that role' do
        described_class.record('reader-host-1', 0.1, ttl_sec: 60)
        described_class.record('writer-host', 9.0, ttl_sec: 60)

        result = selector.select_host([writer, reader1], host_role::WRITER)

        expect(result).to eq(writer)
      end
    end

    context 'when the role is nil' do
      it 'considers hosts of every role' do
        described_class.record('writer-host', 0.5, ttl_sec: 60)
        described_class.record('reader-host-1', 3.0, ttl_sec: 60)

        result = selector.select_host([writer, reader1], nil)

        expect(result).to eq(writer)
      end
    end

    context 'when no host is eligible' do
      it 'returns nil' do
        result = selector.select_host([unavailable_reader], host_role::READER)

        expect(result).to be_nil
      end
    end

    context 'given props that enable the fastest_response plugin' do
      it 'selects a host' do
        result = selector.select_host([reader1], host_role::READER, { wrapper_plugins: 'failover,fastest_response' })

        expect(result).to eq(reader1)
      end
    end

    context 'given props without the fastest_response plugin' do
      it 'raises an error naming the plugin' do
        expect { selector.select_host([reader1], host_role::READER, { wrapper_plugins: 'failover' }) }
          .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::AwsError, /requires the 'fastest_response' plugin/)
      end
    end

    context 'when the connection properties name a cluster with a registered monitor starter' do
      let(:props) { { wrapper_plugins: 'fastest_response', cluster_id: 'cluster-1' } }

      it 'starts that cluster\'s monitor' do
        starter = double('Starter', call: nil)
        described_class.register_monitor_starter('cluster-1', starter)

        selector.select_host([reader1], host_role::READER, props)

        expect(starter).to have_received(:call).once
      end

      it 'records activity before starting the monitor, so the restarted monitor is not idle' do
        order = []
        allow(described_class).to receive(:touch) { order << :touch }
        described_class.register_monitor_starter('cluster-1', -> { order << :start })

        selector.select_host([reader1], host_role::READER, props)

        expect(order).to eq(%i[touch start])
      end

      it 'does not take the starter path when a host has a fresh measurement' do
        starter = double('Starter', call: nil)
        described_class.register_monitor_starter('cluster-1', starter)
        described_class.record('reader-host-1', 2.0, ttl_sec: 60)

        selector.select_host([reader1], host_role::READER, props)

        expect(starter).not_to have_received(:call)
      end

      it 'starts the monitor when the measurements have expired' do
        starter = double('Starter', call: nil)
        described_class.register_monitor_starter('cluster-1', starter)
        described_class.record('reader-host-1', 2.0, ttl_sec: -1)

        selector.select_host([reader1], host_role::READER, props)

        expect(starter).to have_received(:call).once
      end

      it 'tries to start the monitor at most once per retry interval' do
        starter = double('Starter', call: nil)
        described_class.register_monitor_starter('cluster-1', starter)

        3.times { selector.select_host([reader1], host_role::READER, props) }

        expect(starter).to have_received(:call).once
      end

      it 'tries again once the retry interval has passed' do
        starter = double('Starter', call: nil)
        described_class.register_monitor_starter('cluster-1', starter)
        selector.select_host([reader1], host_role::READER, props)
        allow(Process).to receive(:clock_gettime).and_wrap_original do |original, *args|
          original.call(*args) + described_class::MONITOR_START_RETRY_SEC + 1
        end

        selector.select_host([reader1], host_role::READER, props)

        expect(starter).to have_received(:call).twice
      end

      it 'does not start the monitor when no host is eligible' do
        starter = double('Starter', call: nil)
        described_class.register_monitor_starter('cluster-1', starter)

        selector.select_host([unavailable_reader], host_role::READER, props)

        expect(starter).not_to have_received(:call)
      end

      it 'does not start the monitor of another cluster' do
        starter = double('Starter', call: nil)
        described_class.register_monitor_starter('cluster-2', starter)

        selector.select_host([reader1], host_role::READER, props)

        expect(starter).not_to have_received(:call)
      end

      it 'forgets the starters when the cache is cleared' do
        starter = double('Starter', call: nil)
        described_class.register_monitor_starter('cluster-1', starter)
        described_class.clear_cache

        selector.select_host([reader1], host_role::READER, props)

        expect(starter).not_to have_received(:call)
      end
    end

    context 'when no connection properties are given' do
      it 'starts no monitor' do
        starter = double('Starter', call: nil)
        described_class.register_monitor_starter('1', starter)

        selector.select_host([reader1], host_role::READER)

        expect(starter).not_to have_received(:call)
      end
    end
  end

  describe '.release_after_fork' do
    let(:props) { { wrapper_plugins: 'fastest_response', cluster_id: 'cluster-1' } }

    it 'forgets the inherited measurements' do
      described_class.record('reader-host-1', 2.0, ttl_sec: 60)

      described_class.release_after_fork

      expect(described_class.response_time_ms('reader-host-1')).to be_nil
    end

    it 'keeps the registered starters and lets the child start a monitor at once' do
      starter = double('Starter', call: nil)
      described_class.register_monitor_starter('cluster-1', starter)
      selector.select_host([reader1], host_role::READER, props)

      described_class.release_after_fork
      selector.select_host([reader1], host_role::READER, props)

      expect(starter).to have_received(:call).twice
    end
  end

  describe '.connection_opened, .connection_closed and .connections_open?' do
    it 'is open from the first connection until the last one closes' do
      described_class.connection_opened('cluster-1', 1)
      described_class.connection_opened('cluster-1', 2)
      described_class.connection_closed('cluster-1', 1)
      still_open = described_class.connections_open?('cluster-1')
      described_class.connection_closed('cluster-1', 2)

      expect([still_open, described_class.connections_open?('cluster-1')]).to eq([true, false])
    end

    it 'keeps the clusters apart' do
      described_class.connection_opened('cluster-1', 1)

      expect(described_class.connections_open?('cluster-2')).to be(false)
    end

    it 'ignores closing a connection that was never recorded' do
      expect { described_class.connection_closed('cluster-3', 99) }.not_to raise_error
    end

    it 'forgets the connections when a forked child is set up' do
      described_class.connection_opened('cluster-1', 1)

      described_class.release_after_fork

      expect(described_class.connections_open?('cluster-1')).to be(false)
    end

    it 'forgets the connections when the cache is cleared' do
      described_class.connection_opened('cluster-1', 1)

      described_class.clear_cache

      expect(described_class.connections_open?('cluster-1')).to be(false)
    end
  end

  describe '.record and .response_time_ms' do
    context 'when a measurement is recorded' do
      it 'returns the recorded value' do
        described_class.record('reader-host-1', 1.25, ttl_sec: 60)

        expect(described_class.response_time_ms('reader-host-1')).to eq(1.25)
      end
    end

    context 'when a host has no measurement' do
      it 'returns nil' do
        expect(described_class.response_time_ms('unknown')).to be_nil
      end
    end

    context 'when a measurement is removed' do
      it 'returns nil afterwards' do
        described_class.record('reader-host-1', 1.25, ttl_sec: 60)
        described_class.remove('reader-host-1')

        expect(described_class.response_time_ms('reader-host-1')).to be_nil
      end
    end
  end

  describe '.idle_for_sec and .touch' do
    context 'when touched' do
      it 'resets the idle time' do
        allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(1000.0, 1100.0, 1100.0)

        described_class.clear_cache # consumes 1000.0
        described_class.touch # consumes 1100.0

        expect(described_class.idle_for_sec).to eq(0.0) # consumes 1100.0
      end
    end

    context 'when not touched for a while' do
      it 'reports the elapsed time' do
        allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(1000.0, 1700.0)

        described_class.clear_cache # consumes 1000.0

        expect(described_class.idle_for_sec).to eq(700.0) # consumes 1700.0
      end
    end
  end

  describe '.clear_cache' do
    context 'given recorded measurements' do
      it 'forgets all of them' do
        described_class.record('reader-host-1', 1.0, ttl_sec: 60)
        described_class.record('reader-host-2', 2.0, ttl_sec: 60)

        described_class.clear_cache

        expect(described_class.response_time_ms('reader-host-1')).to be_nil
        expect(described_class.response_time_ms('reader-host-2')).to be_nil
      end
    end
  end

  describe '#validate_props!' do
    context 'when wrapper_plugins includes fastest_response' do
      it 'does not raise' do
        expect { selector.validate_props!(Concurrent::Map.new.tap { |m| m[:wrapper_plugins] = 'failover, fastest_response' }) }
          .not_to raise_error
      end
    end

    context 'when wrapper_plugins is not set' do
      it 'raises an error that names the plugin and the current plugins' do
        expect { selector.validate_props!(Concurrent::Map.new) }
          .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::AwsError,
                          /Add 'fastest_response' to wrapper_plugins \(currently: failover,initial_connection\)/)
      end
    end
  end

  describe '.remove and .remove_owned_by' do
    let(:monitor) { Object.new }
    let(:replacement) { Object.new }

    context 'when the removing monitor owns the measurement' do
      it 'removes it' do
        described_class.record('reader-host-1', 1.0, ttl_sec: 60, owner: monitor)

        described_class.remove('reader-host-1', owner: monitor)

        expect(described_class.response_time_ms('reader-host-1')).to be_nil
      end
    end

    context 'when a replacement monitor has recorded the measurement since' do
      it "keeps the replacement monitor's measurement" do
        described_class.record('reader-host-1', 1.0, ttl_sec: 60, owner: replacement)

        described_class.remove('reader-host-1', owner: monitor)

        expect(described_class.response_time_ms('reader-host-1')).to eq(1.0)
      end
    end

    context 'given measurements recorded by two monitors' do
      it 'removes only those of the given monitor' do
        described_class.record('reader-host-1', 1.0, ttl_sec: 60, owner: monitor)
        described_class.record('reader-host-2', 2.0, ttl_sec: 60, owner: replacement)

        described_class.remove_owned_by(monitor)

        expect([described_class.response_time_ms('reader-host-1'), described_class.response_time_ms('reader-host-2')]).to eq([nil, 2.0])
      end
    end
  end
end
