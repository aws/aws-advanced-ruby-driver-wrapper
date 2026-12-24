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
require 'aws_advanced_ruby_driver_wrapper/host/host_weight_pairs'
require 'aws_advanced_ruby_driver_wrapper/host/host_info'

RSpec.describe AwsAdvancedRubyDriverWrapper::Host::HostWeightPairs do
  describe '.parse' do
    it 'parses each pair into a host and its weight' do
      expect(described_class.parse('instance-1:1,instance-2:4')).to eq('instance-1' => 1, 'instance-2' => 4)
    end

    it 'returns no weights for nil or an empty string' do
      expect(described_class.parse(nil)).to eq({})
      expect(described_class.parse('')).to eq({})
    end

    it 'strips whitespace around host names' do
      expect(described_class.parse(' instance-1 :2')).to eq('instance-1' => 2)
    end

    it 'ignores a trailing comma' do
      expect(described_class.parse('instance-1:2,')).to eq('instance-1' => 2)
    end

    it 'lets a later pair for the same host win' do
      expect(described_class.parse('instance-1:2,instance-1:5')).to eq('instance-1' => 5)
    end

    ['instance-1', ':2', 'instance-1:', '   :2', 'instance-1:0', 'instance-1:-1', 'instance-1:1.5', 'instance-1: 2',
     'instance-1:2a', 'instance-1:2:3', 'host/db:2', 'instance-1:2,,instance-2:1'].each do |value|
      it "rejects #{value.inspect}" do
        expect { described_class.parse(value, :round_robin_host_weight_pairs) }
          .to raise_error(ArgumentError, /round_robin_host_weight_pairs must be a comma-separated list of <host>:<weight> pairs/)
      end
    end
  end

  describe '.parse_weight' do
    it 'parses integers and integer strings' do
      expect(described_class.parse_weight(3)).to eq(3)
      expect(described_class.parse_weight('3')).to eq(3)
    end

    it 'returns the minimum weight for nil or an empty string' do
      expect(described_class.parse_weight(nil)).to eq(described_class::MIN_WEIGHT)
      expect(described_class.parse_weight('')).to eq(described_class::MIN_WEIGHT)
    end

    [0, -1, '0', '1.5', '1a', 'abc', 1.5, ' 2', '2 ', '   ', '+2', '1_000', '0x2'].each do |value|
      it "rejects #{value.inspect}" do
        expect { described_class.parse_weight(value, :round_robin_default_weight) }
          .to raise_error(ArgumentError, /round_robin_default_weight must be an integer greater than or equal to 1/)
      end
    end
  end

  describe '.warn_unmatched' do
    let(:logger) { AwsAdvancedRubyDriverWrapper.logger }
    let(:topology) do
      [
        AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'instance-1.example.com', id: 'instance-1'),
        AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'instance-2.example.com', id: 'Instance-2')
      ]
    end

    before { allow(logger).to receive(:warn) }
    after { described_class.clear_checked_values }

    def warn_unmatched(value, topology: self.topology, **opts)
      described_class.warn_unmatched(value, topology, :weight_pairs, **opts)
    end

    it 'warns about the names that match no instance ID, as configured, listing the known IDs' do
      warn_unmatched('instance-1:2,Instance-9:3')

      expect(logger).to have_received(:warn).with(
        'weight_pairs names hosts that are not in the current cluster topology, so their weights have no effect: Instance-9. ' \
        'Known instance IDs (host names are also accepted): Instance-2, instance-1. Names are matched case-insensitively.'
      )
    end

    it 'does not warn when every name matches an instance ID, whatever its case' do
      warn_unmatched('INSTANCE-1:2,instance-2:3')

      expect(logger).not_to have_received(:warn)
    end

    it 'matches host names as well as instance IDs, whatever their case' do
      warn_unmatched('INSTANCE-1.example.com:2,instance-2:1')

      expect(logger).not_to have_received(:warn)
    end

    it 'raises for a malformed value every time, not only the first' do
      2.times { expect { warn_unmatched('instance-9') }.to raise_error(ArgumentError) }
    end

    it 'warns once per configured value, without checking a value again' do
      warn_unmatched('instance-9:2')
      expect(described_class).not_to receive(:parse)
      warn_unmatched('instance-9:2')

      expect(logger).to have_received(:warn).once
    end

    it 'does not check a value whose names all matched again' do
      warn_unmatched('instance-1:2')
      expect(described_class).not_to receive(:parse)
      warn_unmatched('instance-1:2')

      expect(logger).not_to have_received(:warn)
    end

    it 'checks a value once for each cluster that uses it' do
      other_cluster = [AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'reader-b.example.com', id: 'reader-b')]
      warn_unmatched('instance-1:2', cluster_id: 'cluster-a')
      warn_unmatched('instance-1:2', topology: other_cluster, cluster_id: 'cluster-b')
      warn_unmatched('instance-1:2', topology: other_cluster, cluster_id: 'cluster-b')

      expect(logger).to have_received(:warn).once.with(/no effect: instance-1\. Known instance IDs .*: reader-b\./)
    end

    it 'does not check a value again when the topology changes' do
      warn_unmatched('instance-1:2,instance-3:1', topology: topology + [
        AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'instance-3.example.com', id: 'instance-3')
      ])
      warn_unmatched('instance-1:2,instance-3:1')

      expect(logger).not_to have_received(:warn)
    end

    it 'warns about a different value' do
      warn_unmatched('instance-9:2')
      warn_unmatched('instance-9:2,instance-1:1')

      expect(logger).to have_received(:warn).twice
    end

    it 'warns about the same value again after the checked values are cleared' do
      warn_unmatched('instance-9:2')
      described_class.clear_checked_values
      warn_unmatched('instance-9:2')

      expect(logger).to have_received(:warn).twice
    end

    it 'checks nothing until a host has an instance ID, and still warns once one does' do
      endpoint = [AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'my-cluster.cluster-xyz.us-east-1.rds.amazonaws.com')]
      warn_unmatched('instance-9:2', topology: endpoint)
      warn_unmatched('instance-9:2', topology: [])
      expect(logger).not_to have_received(:warn)

      warn_unmatched('instance-9:2')
      expect(logger).to have_received(:warn).once
    end

    it 'does not warn when no weights are configured' do
      warn_unmatched(nil)
      warn_unmatched('')

      expect(logger).not_to have_received(:warn)
    end
  end
end
