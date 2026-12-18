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

require 'net/http'
require 'json'
require_relative 'test_environment'
require_relative 'test_utils'

module Integration
  class ProxyHelper
    # Toxiproxy's client is a memoized class level Net::HTTP object and Toxiproxy.host= closes it, so two
    # threads driving proxies at once can close the socket out from under an in flight request, surfacing as
    # 'IOError: stream closed in another thread'. Background threads that re-enable connectivity after a
    # simulated failure can overlap with the next test's preparation, so every interaction with Toxiproxy is
    # serialized here.
    TOXIPROXY_MUTEX = Mutex.new

    LATENCY_TOXIC_NAME = 'latency'

    class << self
      def disable_all_connectivity
        TestEnvironment.current.proxy_infos.each { |p| disable_proxy_instance(p) }
      end

      # Cuts connectivity to every proxied instance endpoint, leaving the proxied cluster endpoints up.
      # ProxyHelper.disable_all_connectivity takes the cluster endpoints down as well.
      def disable_instance_connectivity
        TestEnvironment.current.proxy_instances.each { |instance| Integration::ProxyHelper.disable_connectivity(instance.instance_id) }
      end

      def disable_connectivity(instance_name)
        disable_proxy(instance_name)
      end

      def silence_connectivity(instance_name)
        disable_proxy_connectivity(TestEnvironment.current.proxy_info(instance_name))
      end

      def enable_all_connectivity
        TestEnvironment.current.proxy_infos.each { |p| enable_proxy_instance(p) }
      end

      def enable_connectivity(instance_name)
        enable_proxy(instance_name)
      end

      def disable_proxy(instance_name)
        disable_proxy_instance(TestEnvironment.current.proxy_info(instance_name))
      end

      def enable_proxy(instance_name)
        enable_proxy_instance(TestEnvironment.current.proxy_info(instance_name))
      end

      def restore_connectivity(instance_name)
        enable_proxy_connectivity(TestEnvironment.current.proxy_info(instance_name))
      end

      # Delays every response from an instance by adding a Toxiproxy latency toxic to its proxy.
      #
      # @param instance_name [String] the instance id the proxy was registered under
      # @param latency_ms [Integer] the delay added to each downstream chunk, in milliseconds
      def set_latency(instance_name, latency_ms)
        proxy_info = TestEnvironment.current.proxy_info(instance_name)
        clear_proxy_latency(proxy_info)
        add_latency_toxic(proxy_info, latency_ms)
        TestUtils.logger.debug("Testing.SetLatency: #{proxy_info.proxy.name} #{latency_ms}ms")
      end

      # Removes the latency toxic from every proxy.
      def clear_all_latencies
        TestEnvironment.current.proxy_infos.each { |p| clear_proxy_latency(p) }
      end

      private

      def disable_proxy_instance(proxy_info)
        TOXIPROXY_MUTEX.synchronize do
          Toxiproxy.host = "http://#{proxy_info.control_host}:#{proxy_info.control_port}"
          proxy_info.proxy.disable
        end
        TestUtils.logger.debug("Testing.DisabledProxy: #{proxy_info.proxy.name}")
      end

      def enable_proxy_instance(proxy_info)
        TOXIPROXY_MUTEX.synchronize do
          Toxiproxy.host = "http://#{proxy_info.control_host}:#{proxy_info.control_port}"
          proxy_info.proxy.enable
        end
        TestUtils.logger.debug("Testing.EnabledProxy: #{proxy_info.proxy.name}")
      end

      def disable_proxy_connectivity(proxy_info)
        # add_toxic uses its own connection rather than the Toxiproxy client, so it stays outside the lock.
        TOXIPROXY_MUTEX.synchronize do
          Toxiproxy.host = "http://#{proxy_info.control_host}:#{proxy_info.control_port}"
        end
        add_toxic(proxy_info, 'DOWN-STREAM', 'downstream')
        add_toxic(proxy_info, 'UP-STREAM', 'upstream')
        TestUtils.logger.debug("Testing.DisabledConnectivity: #{proxy_info.proxy.name}")
      end

      def add_toxic(proxy_info, name, stream)
        uri = URI("http://#{proxy_info.control_host}:#{proxy_info.control_port}/proxies/#{URI.encode_www_form_component(proxy_info.proxy.name)}/toxics")
        body = JSON.generate(type: 'bandwidth', name: name, stream: stream, toxicity: 1.0, attributes: { rate: 0 })
        req = Net::HTTP::Post.new(uri, 'Content-Type' => 'application/json')
        req.body = body
        Net::HTTP.start(uri.host, uri.port) { |http| http.request(req) }
      end

      def add_latency_toxic(proxy_info, latency_ms)
        uri = URI("http://#{proxy_info.control_host}:#{proxy_info.control_port}/proxies/#{URI.encode_www_form_component(proxy_info.proxy.name)}/toxics")
        body = JSON.generate(type: 'latency', name: LATENCY_TOXIC_NAME, stream: 'downstream', toxicity: 1.0,
                             attributes: { latency: latency_ms })
        req = Net::HTTP::Post.new(uri, 'Content-Type' => 'application/json')
        req.body = body
        Net::HTTP.start(uri.host, uri.port) { |http| http.request(req) }
      end

      def clear_proxy_latency(proxy_info)
        TOXIPROXY_MUTEX.synchronize do
          Toxiproxy.host = "http://#{proxy_info.control_host}:#{proxy_info.control_port}"
          proxy_info.proxy.toxics.each { |toxic| toxic.destroy if toxic.name == LATENCY_TOXIC_NAME }
        end
      end

      def enable_proxy_connectivity(proxy_info)
        TOXIPROXY_MUTEX.synchronize do
          Toxiproxy.host = "http://#{proxy_info.control_host}:#{proxy_info.control_port}"
          proxy_info.proxy.toxics.each do |toxic|
            toxic.destroy if %w[DOWN-STREAM UP-STREAM].include?(toxic.name)
          end
        end
        TestUtils.logger.debug("Testing.EnabledConnectivity: #{proxy_info.proxy.name}")
      end

      def assign_toxiproxy_host(proxy_info)
        target = "http://#{proxy_info.control_host}:#{proxy_info.control_port}"
        # Only reset the HTTP client if the host has actually changed.
        # Toxiproxy.host= closes the persistent Net::HTTP connection on every call,
        # which can cause IOError if a prior response is still being read.
        current = Toxiproxy.instance_variable_get(:@uri)
        Toxiproxy.host = target unless current&.to_s == target
      end
    end
  end
end
