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
require 'aws_advanced_ruby_driver_wrapper/host/round_robin_host_selector'
require 'aws_advanced_ruby_driver_wrapper/host/host_info'
require 'aws_advanced_ruby_driver_wrapper/host/host_role'
require 'aws_advanced_ruby_driver_wrapper/host/host_availability'

RSpec.describe AwsAdvancedRubyDriverWrapper::Host::RoundRobinHostSelector do
  let(:host_role) { AwsAdvancedRubyDriverWrapper::Host::HostRole }
  let(:selector) { described_class.new }

  def host(index, role: host_role::READER, availability: AwsAdvancedRubyDriverWrapper::Host::HostAvailability::AVAILABLE)
    AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(
      host: "host-#{index}", port: 5432, role: role, availability: availability, id: "instance-#{index}"
    )
  end

  let(:writer) { host(0, role: host_role::WRITER) }
  let(:reader1) { host(1) }
  let(:reader2) { host(2) }
  let(:reader3) { host(3) }
  let(:reader4) { host(4) }

  # Unsorted on purpose: the selector cycles in order of host name, whatever order the hosts are given in.
  let(:hosts123) { [writer, reader2, reader3, reader1] }
  let(:hosts1234) { [writer, reader4, reader2, reader3, reader1] }
  let(:hosts13) { [writer, reader3, reader1] }
  let(:hosts14) { [writer, reader4, reader1] }
  let(:hosts23) { [writer, reader3, reader2] }

  let(:default_props) { {} }
  let(:weighted_props) { { round_robin_host_weight_pairs: 'instance-0:1,instance-1:3,instance-2:2,instance-3:1' } }

  after do
    described_class.clear_cache
    AwsAdvancedRubyDriverWrapper::Host::HostWeightPairs.clear_checked_values
  end

  # @return [Array<String>] the host names selected by +count+ consecutive selections
  def select_hosts(hosts, props, count, role: host_role::READER)
    Array.new(count) { selector.select_host(hosts, role, props)&.host }
  end

  def cached_weights
    described_class.cluster_states.get(reader1.host).weights
  end

  describe 'invalid configuration' do
    {
      'an empty host' => { round_robin_host_weight_pairs: 'instance-0:1,:3,instance-2:2' },
      'an empty weight' => { round_robin_host_weight_pairs: 'instance-0:1,instance-1:,instance-2:2' },
      'a zero weight' => { round_robin_host_weight_pairs: 'instance-0:1,instance-1:0,instance-2:2' },
      'a pair without a colon' => { round_robin_host_weight_pairs: 'instance-0:1,instance-1,instance-2:2' },
      'a float weight' => { round_robin_host_weight_pairs: 'instance-0:1,instance-1:1.123,instance-2:2' },
      'a negative weight' => { round_robin_host_weight_pairs: 'instance-0:1,instance-1:-1,instance-2:2' },
      'a non-numeric weight' => { round_robin_host_weight_pairs: 'instance-0:1,instance-1:1a,instance-2:2' },
      'a zero default weight' => { round_robin_default_weight: '0' },
      'a float default weight' => { round_robin_default_weight: '1.123' },
      'a negative default weight' => { round_robin_default_weight: -1 },
      'a non-numeric default weight' => { round_robin_default_weight: '1a' }
    }.each do |description, props|
      it "raises an ArgumentError for #{description}" do
        expect { selector.select_host(hosts123, host_role::READER, props) }.to raise_error(ArgumentError)
      end
    end

    it 'does not cache a cluster whose configuration is invalid' do
      expect { selector.select_host(hosts123, host_role::READER, { round_robin_default_weight: '0' }) }.to raise_error(ArgumentError)
      expect(described_class.cluster_states.get(reader1.host)).to be_nil
    end

    it 'keeps the current weights and position when the new configuration is invalid' do
      expect(select_hosts(hosts123, weighted_props, 2)).to eq(%w[host-1 host-1])

      expect { selector.select_host(hosts123, host_role::READER, { round_robin_host_weight_pairs: 'bad' }) }.to raise_error(ArgumentError)

      expect(select_hosts(hosts123, weighted_props, 2)).to eq(%w[host-1 host-2])
    end
  end

  describe '#select_host' do
    it 'returns nil when no host matches the requested role' do
      expect(selector.select_host([writer], host_role::READER, default_props)).to be_nil
    end

    it 'returns nil for an empty host list' do
      expect(selector.select_host([], host_role::READER, default_props)).to be_nil
    end

    it 'skips unavailable hosts' do
      unavailable = host(2, availability: AwsAdvancedRubyDriverWrapper::Host::HostAvailability::UNAVAILABLE)

      expect(select_hosts([reader1, unavailable, reader3], default_props, 3)).to eq(%w[host-1 host-3 host-1])
    end

    it 'cycles through every host when role is nil' do
      expect(select_hosts(hosts123, default_props, 5, role: nil)).to eq(%w[host-0 host-1 host-2 host-3 host-0])
    end

    it 'cycles through the hosts in order of host name' do
      expect(select_hosts(hosts123, default_props, 4)).to eq(%w[host-1 host-2 host-3 host-1])
    end

    it 'cycles through the hosts when no properties are given' do
      expect(select_hosts(hosts123, nil, 4)).to eq(%w[host-1 host-2 host-3 host-1])
    end

    it 'accepts a Concurrent::Map of properties' do
      props = Concurrent::Map.new.tap { |map| map[:round_robin_host_weight_pairs] = 'instance-1:2' }

      expect(select_hosts(hosts123, props, 4)).to eq(%w[host-1 host-1 host-2 host-3])
    end

    it 'selects each host as many times in a row as its weight' do
      expect(select_hosts(hosts123, weighted_props, 7)).to eq(%w[host-1 host-1 host-1 host-2 host-2 host-3 host-1])
    end

    it 'uses the default weight for hosts without a configured weight' do
      props = { round_robin_host_weight_pairs: 'instance-1:3', round_robin_default_weight: 2 }

      expect(select_hosts(hosts123, props, 8)).to eq(%w[host-1 host-1 host-1 host-2 host-2 host-3 host-3 host-1])
    end

    it 'matches weights by host name as well as by instance ID, whatever the case' do
      props = { round_robin_host_weight_pairs: 'HOST-1:3,host-2:2' }

      expect(select_hosts(hosts123, props, 7)).to eq(%w[host-1 host-1 host-1 host-2 host-2 host-3 host-1])
    end

    it 'matches weights by host name for hosts without an instance ID' do
      hosts = %w[host-a host-b].map { |name| AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: name, role: host_role::READER) }

      expect(select_hosts(hosts, { round_robin_host_weight_pairs: 'HOST-A:2' }, 4)).to eq(%w[host-a host-a host-b host-a])
    end

    it 'prefers the weight keyed by instance ID over the one keyed by host name' do
      props = { round_robin_host_weight_pairs: 'host-1:3,instance-1:2' }

      expect(select_hosts(hosts123, props, 4)).to eq(%w[host-1 host-1 host-2 host-3])
    end

    it 'accepts whitespace around the host names' do
      props = { round_robin_host_weight_pairs: ' instance-1 :2, instance-2:1' }

      expect(select_hosts(hosts123, props, 4)).to eq(%w[host-1 host-1 host-2 host-3])
    end

    it 'matches configured instance IDs case-insensitively' do
      props = { round_robin_host_weight_pairs: 'INSTANCE-1:2,Instance-2:3' }

      expect(select_hosts(hosts123, props, 7)).to eq(%w[host-1 host-1 host-2 host-2 host-2 host-3 host-1])
    end

    it 'matches host instance IDs case-insensitively' do
      upper = AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'host-1', port: 5432, role: host_role::READER, id: 'INSTANCE-1')
      props = { round_robin_host_weight_pairs: 'instance-1:2' }

      expect(select_hosts([upper, reader2], props, 4)).to eq(%w[host-1 host-1 host-2 host-1])
    end

    it 'uses the default weight for hosts without an instance ID' do
      no_id = AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'host-1', port: 5432, role: host_role::READER)

      expect(select_hosts([no_id, reader2], weighted_props, 3)).to eq(%w[host-1 host-2 host-2])
    end

    it 'restarts the cycle with the new weights when the weights change' do
      expect(select_hosts(hosts123, weighted_props, 7)).to eq(%w[host-1 host-1 host-1 host-2 host-2 host-3 host-1])

      new_props = { round_robin_host_weight_pairs: 'instance-0:1,instance-1:1,instance-2:3,instance-3:2' }
      expect(select_hosts(hosts123, new_props, 7)).to eq(%w[host-1 host-2 host-2 host-2 host-3 host-3 host-1])
    end

    it 'restarts the cycle without weights when the weights change to an empty string' do
      expect(select_hosts(hosts123, weighted_props, 7)).to eq(%w[host-1 host-1 host-1 host-2 host-2 host-3 host-1])

      expect(select_hosts(hosts123, { round_robin_host_weight_pairs: '' }, 3)).to eq(%w[host-1 host-2 host-3])
      expect(cached_weights).to be_empty

      new_props = { round_robin_host_weight_pairs: 'instance-0:1,instance-1:1,instance-2:3,instance-3:2' }
      expect(select_hosts(hosts123, new_props, 7)).to eq(%w[host-1 host-2 host-2 host-2 host-3 host-3 host-1])
    end

    it 'keeps the current weights when the weights property is unset' do
      selector.select_host(hosts123, host_role::READER, weighted_props)
      selector.select_host(hosts123, host_role::READER, default_props)

      expect(cached_weights.size).to eq(4)
    end

    it 'applies weights configured after the cluster was first seen' do
      selector.select_host(hosts123, host_role::READER, default_props)
      expect(cached_weights).to be_empty

      selector.select_host(hosts123, host_role::READER, weighted_props)
      expect(cached_weights.size).to eq(4)
    end

    it 'drops the weights of hosts removed from the configuration' do
      selector.select_host(hosts123, host_role::READER, weighted_props)
      selector.select_host(hosts123, host_role::READER, { round_robin_host_weight_pairs: 'instance-1:2' })

      expect(cached_weights).to eq('instance-1' => 2)
    end

    it 'applies a changed default weight' do
      expect(select_hosts(hosts123, default_props, 3)).to eq(%w[host-1 host-2 host-3])

      expect(select_hosts(hosts123, { round_robin_default_weight: '2' }, 4)).to eq(%w[host-1 host-1 host-2 host-2])
    end

    it 'keeps the configured default weight when a later caller leaves it unset' do
      expect(select_hosts(hosts123, { round_robin_default_weight: 2 }, 2)).to eq(%w[host-1 host-1])

      expect(select_hosts(hosts123, default_props, 3)).to eq(%w[host-2 host-2 host-3])
      expect(described_class.cluster_states.get(reader1.host).default_weight).to eq(2)
    end

    it 'uses a default weight of 1 when none has been configured' do
      expect(select_hosts(hosts123, default_props, 3)).to eq(%w[host-1 host-2 host-3])
      expect(described_class.cluster_states.get(reader1.host).default_weight).to eq(1)
    end

    it 'keeps the position in the cycle when only the default weight changes' do
      expect(select_hosts(hosts123, default_props, 1)).to eq(%w[host-1])

      expect(select_hosts(hosts123, { round_robin_default_weight: '2' }, 3)).to eq(%w[host-2 host-2 host-3])
    end

    it 'leaves the state unchanged when new weights are valid but the new default weight is not' do
      expect(select_hosts(hosts123, weighted_props, 1)).to eq(%w[host-1])

      invalid = { round_robin_host_weight_pairs: 'instance-2:5', round_robin_default_weight: '0' }
      expect { selector.select_host(hosts123, host_role::READER, invalid) }.to raise_error(ArgumentError)

      expect(cached_weights.size).to eq(4)
      expect(select_hosts(hosts123, weighted_props, 3)).to eq(%w[host-1 host-1 host-2])
    end

    it 'restarts the cycle when callers alternate between different host weights' do
      first = { round_robin_host_weight_pairs: 'instance-1:2' }
      second = { round_robin_host_weight_pairs: 'instance-2:2' }

      expect(Array.new(4) { |i| selector.select_host(hosts123, host_role::READER, i.even? ? first : second).host })
        .to eq(%w[host-1 host-1 host-1 host-1])
    end

    it 'restarts the cycle once the cluster state expires' do
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(now)
      expect(select_hosts(hosts123, default_props, 2)).to eq(%w[host-1 host-2])

      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(now + described_class::CACHE_TTL_SEC + 1)
      expect(select_hosts(hosts123, default_props, 2)).to eq(%w[host-1 host-2])
    end

    it 'restarts the cycle after clear_cache' do
      expect(select_hosts(hosts123, default_props, 2)).to eq(%w[host-1 host-2])

      described_class.clear_cache

      expect(select_hosts(hosts123, default_props, 2)).to eq(%w[host-1 host-2])
    end

    it 'includes hosts added to the cluster' do
      expect(select_hosts(hosts123, default_props, 3)).to eq(%w[host-1 host-2 host-3])
      expect(select_hosts(hosts1234, default_props, 1)).to eq(%w[host-4])
    end

    it 'continues the cycle when hosts are removed from the cluster' do
      expect(select_hosts(hosts123, default_props, 1)).to eq(%w[host-1])
      expect(select_hosts(hosts13, default_props, 2)).to eq(%w[host-3 host-1])
    end

    it 'restarts the cycle when the last selected host is no longer eligible' do
      expect(select_hosts(hosts123, default_props, 2)).to eq(%w[host-1 host-2])
      expect(select_hosts(hosts13, default_props, 2)).to eq(%w[host-1 host-3])
    end

    it 'keeps separate cycles for host lists that do not overlap' do
      expect(select_hosts(hosts14, default_props, 1)).to eq(%w[host-1])
      expect(select_hosts(hosts23, default_props, 1)).to eq(%w[host-2])
      expect(select_hosts(hosts14, default_props, 1)).to eq(%w[host-4])
    end

    it 'shares the cycle between selector instances' do
      expect(selector.select_host(hosts123, host_role::READER, default_props).host).to eq('host-1')
      expect(described_class.new.select_host(hosts123, host_role::READER, default_props).host).to eq('host-2')
    end

    it 'selects each host equally often across concurrent callers' do
      args = [hosts123, host_role::READER, weighted_props]
      round_robin = selector
      threads = Array.new(6) { Thread.new { Array.new(50) { round_robin.select_host(*args).host } } }
      counts = threads.flat_map(&:value).tally

      # 300 selections over a cycle of 6 (weights 3, 2, 1) is exactly 50 cycles.
      expect(counts).to eq('host-1' => 150, 'host-2' => 100, 'host-3' => 50)
    end
  end

  describe '#warn_unmatched_weights' do
    let(:logger) { AwsAdvancedRubyDriverWrapper.logger }

    before { allow(logger).to receive(:warn) }

    it 'warns once about configured names that are not in the topology' do
      props = { round_robin_host_weight_pairs: 'instance-0:2,INSTANCE-1:3,instance-9:2' }
      2.times { selector.warn_unmatched_weights(hosts123, props) }

      expect(logger).to have_received(:warn).once.with(
        /\Around_robin_host_weight_pairs .* no effect: instance-9\. Known instance IDs .*: instance-0, instance-1, instance-2, instance-3\./
      )
    end

    it 'matches host names as well as instance IDs' do
      selector.warn_unmatched_weights(hosts123, { round_robin_host_weight_pairs: 'HOST-1:2,instance-2:3' })
      expect(logger).not_to have_received(:warn)

      selector.warn_unmatched_weights(hosts123, { round_robin_host_weight_pairs: 'host-9:2' })
      expect(logger).to have_received(:warn).with(/no effect: host-9\. Known instance IDs \(host names are also accepted\): /)
    end

    it 'does nothing without weights' do
      selector.warn_unmatched_weights(hosts123, nil)
      selector.warn_unmatched_weights(hosts123, {})

      expect(logger).not_to have_received(:warn)
    end

    it 'does not warn while selecting, even from only some of the named hosts' do
      selector.select_host([reader2], host_role::READER, { round_robin_host_weight_pairs: 'instance-1:2' })

      expect(logger).not_to have_received(:warn)
    end
  end
end
