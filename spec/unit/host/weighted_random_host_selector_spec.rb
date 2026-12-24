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
require 'aws_advanced_ruby_driver_wrapper/host/weighted_random_host_selector'
require 'aws_advanced_ruby_driver_wrapper/host/host_info'
require 'aws_advanced_ruby_driver_wrapper/host/host_role'
require 'aws_advanced_ruby_driver_wrapper/host/host_availability'

RSpec.describe AwsAdvancedRubyDriverWrapper::Host::WeightedRandomHostSelector do
  let(:host_role) { AwsAdvancedRubyDriverWrapper::Host::HostRole }
  let(:availability) { AwsAdvancedRubyDriverWrapper::Host::HostAvailability }
  let(:random) { instance_double(Random) }
  let(:selector) { described_class.new(random: random) }

  after { AwsAdvancedRubyDriverWrapper::Host::HostWeightPairs.clear_checked_values }

  def host(index, role: host_role::READER, availability: AwsAdvancedRubyDriverWrapper::Host::HostAvailability::AVAILABLE, weight: 100)
    AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(
      host: "instance-#{index}.cluster-xyz.us-east-1.rds.amazonaws.com", port: 5432, role: role,
      availability: availability, id: "instance-#{index}", weight: weight
    )
  end

  let(:writer) { host(0, role: host_role::WRITER) }
  let(:reader1) { host(1) }
  let(:reader2) { host(2) }
  let(:reader3) { host(3) }
  let(:hosts) { [writer, reader1, reader2, reader3] }
  let(:weighted_props) { { weighted_random_host_weight_pairs: 'instance-0:5,instance-1:3,instance-2:2' } }

  # @return [Array<String>] the instance IDs selected for each roll, in order
  def select_for_rolls(rolls, props, role: host_role::READER)
    rolls.map do |roll|
      allow(random).to receive(:rand).and_return(roll)
      selector.select_host(hosts, role, props)&.id
    end
  end

  describe '#select_host' do
    it 'selects each host for a share of the rolls proportional to its weight' do
      expect(select_for_rolls([0, 2, 3, 4, 5], weighted_props))
        .to eq(%w[instance-1 instance-1 instance-2 instance-2 instance-3])
    end

    it 'rolls over the total weight of the eligible hosts' do
      expect(random).to receive(:rand).with(6).and_return(0)

      selector.select_host(hosts, host_role::READER, weighted_props)
    end

    it 'gives hosts not named in the weight pairs a weight of 1 by default' do
      expect(random).to receive(:rand).with(5).and_return(4)

      expect(selector.select_host(hosts, host_role::READER, { weighted_random_host_weight_pairs: 'instance-1:3' })).to eq(reader3)
    end

    it 'gives hosts not named in the weight pairs the configured default weight' do
      props = { weighted_random_host_weight_pairs: 'instance-1:3', weighted_random_default_weight: 4 }
      expect(random).to receive(:rand).with(11).and_return(7)

      expect(selector.select_host(hosts, host_role::READER, props)).to eq(reader3)
    end

    it 'applies the default weight to every host when no weight pairs are configured' do
      expect(random).to receive(:rand).with(6).and_return(3)

      expect(selector.select_host(hosts, host_role::READER, { weighted_random_default_weight: '2' })).to eq(reader2)
    end

    it 'matches weights by host name as well as by instance ID' do
      props = { weighted_random_host_weight_pairs: "#{reader2.host}:4" }
      expect(random).to receive(:rand).with(6).and_return(1)

      expect(selector.select_host(hosts, host_role::READER, props)).to eq(reader2)
    end

    it 'matches configured names case-insensitively' do
      props = { weighted_random_host_weight_pairs: "INSTANCE-1:3,#{reader2.host.upcase}:2" }
      expect(random).to receive(:rand).with(6).and_return(4)

      expect(selector.select_host(hosts, host_role::READER, props)).to eq(reader2)
    end

    it 'matches hosts whose instance ID or host name has uppercase letters' do
      hosts[1] = AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'Instance-1.Example.com', role: host_role::READER, id: 'Instance-1')
      hosts[2] = AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'Instance-2.Example.com', role: host_role::READER)
      props = { weighted_random_host_weight_pairs: 'instance-1:3,instance-2.example.com:2' }
      expect(random).to receive(:rand).with(6).and_return(3)

      expect(selector.select_host(hosts, host_role::READER, props)).to eq(hosts[2])
    end

    it 'prefers the weight keyed by instance ID over the one keyed by host name' do
      props = { weighted_random_host_weight_pairs: "#{reader1.host}:4,instance-1:2" }
      expect(random).to receive(:rand).with(4).and_return(0)

      selector.select_host(hosts, host_role::READER, props)
    end

    it 'selects uniformly when no weights are configured' do
      expect(select_for_rolls([0, 1, 2], {})).to eq(%w[instance-1 instance-2 instance-3])
      expect(select_for_rolls([0, 1, 2], nil)).to eq(%w[instance-1 instance-2 instance-3])
    end

    it 'ignores the weight stored on the host by the topology' do
      hosts[1] = host(1, weight: 10_000)
      expect(random).to receive(:rand).with(3).and_return(1)

      expect(selector.select_host(hosts, host_role::READER, {})).to eq(reader2)
    end

    it 'reads the weights from a Concurrent::Map' do
      props = Concurrent::Map.new.tap { |map| map[:weighted_random_host_weight_pairs] = 'instance-3:8' }
      expect(random).to receive(:rand).with(10).and_return(9)

      expect(selector.select_host(hosts, host_role::READER, props)).to eq(reader3)
    end

    it 'selects among hosts of every role when no role is requested' do
      expect(select_for_rolls([0, 4, 9], weighted_props, role: nil)).to eq(%w[instance-0 instance-0 instance-2])
    end

    it 'selects only the writer when the writer role is requested' do
      expect(select_for_rolls([0, 4], weighted_props, role: host_role::WRITER)).to eq(%w[instance-0 instance-0])
    end

    it 'skips unavailable hosts' do
      hosts[1] = host(1, availability: availability::UNAVAILABLE)
      expect(random).to receive(:rand).with(3).and_return(0)

      expect(selector.select_host(hosts, host_role::READER, weighted_props)).to eq(reader2)
    end

    it 'returns nil without rolling when no hosts are eligible' do
      expect(random).not_to receive(:rand)

      expect(selector.select_host([writer], host_role::READER, weighted_props)).to be_nil
      expect(selector.select_host([], nil, weighted_props)).to be_nil
      expect(selector.select_host([host(1, availability: availability::UNAVAILABLE)], nil, weighted_props)).to be_nil
    end

    ['instance-1:0', 'instance-1', ':3', 'instance-1:', 'instance-1:-2', 'instance-1:1.5', 'instance-1:a'].each do |value|
      it "raises ArgumentError for the invalid weight pairs #{value.inspect}" do
        expect { selector.select_host(hosts, host_role::READER, { weighted_random_host_weight_pairs: value }) }
          .to raise_error(ArgumentError, /weighted_random_host_weight_pairs must be a comma-separated list.*#{Regexp.escape(value)}/)
      end
    end

    [0, '0', '-1', '1.5', ' 2', 'a'].each do |value|
      it "raises ArgumentError for the invalid default weight #{value.inspect}" do
        expect { selector.select_host(hosts, host_role::READER, { weighted_random_default_weight: value }) }
          .to raise_error(ArgumentError, /weighted_random_default_weight must be an integer greater than or equal to 1/)
      end
    end

    it 'distributes selections in proportion to the weights with a real random source' do
      selector = described_class.new(random: Random.new(1234))
      counts = Array.new(10_000) { selector.select_host(hosts, host_role::READER, weighted_props).id }.tally

      expect(counts['instance-1']).to be_within(300).of(5000)
      expect(counts['instance-2']).to be_within(300).of(3333)
      expect(counts['instance-3']).to be_within(300).of(1667)
    end

    it "draws from Ruby's default generator, which is reseeded in forked processes, when no source is given" do
      expect(Random).to receive(:rand).with(6).and_return(5)

      expect(described_class.new.select_host(hosts, host_role::READER, weighted_props)).to eq(reader3)
    end

    it 'returns nil if the random source rolls outside the total weight' do
      allow(random).to receive(:rand).and_return(6)

      expect(selector.select_host(hosts, host_role::READER, weighted_props)).to be_nil
    end

    it 'selects with the default random source' do
      expect([reader1, reader2, reader3]).to include(described_class.new.select_host(hosts, host_role::READER, weighted_props))
    end
  end

  describe '#warn_unmatched_weights' do
    let(:logger) { AwsAdvancedRubyDriverWrapper.logger }

    before { allow(logger).to receive(:warn) }

    it 'warns once about configured names that match no instance ID or host name in the topology' do
      props = { weighted_random_host_weight_pairs: "instance-0:2,#{reader1.host.upcase}:3,instance-9:2" }
      2.times { selector.warn_unmatched_weights(hosts, props) }

      expect(logger).to have_received(:warn).once.with(
        /\Aweighted_random_host_weight_pairs .* no effect: instance-9\. Known instance IDs \(host names are also accepted\): instance-0, /
      )
    end

    it 'does not warn when every name matches' do
      selector.warn_unmatched_weights(hosts, weighted_props)

      expect(logger).not_to have_received(:warn)
    end

    it 'checks the same weights once for each cluster_id' do
      props = { weighted_random_host_weight_pairs: 'instance-9:2' }
      selector.warn_unmatched_weights(hosts, props.merge(cluster_id: 'cluster-a'))
      selector.warn_unmatched_weights(hosts, props.merge(cluster_id: 'cluster-a'))
      selector.warn_unmatched_weights(hosts, props.merge(cluster_id: 'cluster-b'))

      expect(logger).to have_received(:warn).twice
    end

    it 'treats an Integer cluster_id and its String form as the same cluster' do
      props = { weighted_random_host_weight_pairs: 'instance-9:2' }
      selector.warn_unmatched_weights(hosts, props.merge(cluster_id: 1))
      selector.warn_unmatched_weights(hosts, props.merge(cluster_id: '1'))

      expect(logger).to have_received(:warn).once
    end

    it 'does nothing without weights' do
      selector.warn_unmatched_weights(hosts, nil)
      selector.warn_unmatched_weights(hosts, {})

      expect(logger).not_to have_received(:warn)
    end

    it 'does not warn while selecting, even from only some of the named hosts' do
      allow(random).to receive(:rand).and_return(0)
      selector.select_host([reader2], host_role::READER, weighted_props)

      expect(logger).not_to have_received(:warn)
    end
  end
end
