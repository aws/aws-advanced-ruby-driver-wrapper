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
end
