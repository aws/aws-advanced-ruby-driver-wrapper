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

require_relative '../errors'

module ActiveRecord
  module ConnectionAdapters
    # Lets ActiveRecord re-run a query it marked safe to repeat (allow_retry) after the wrapper replaced the
    # physical connection outside a transaction, as it already does after reconnecting a dropped connection.
    #
    # By the time ActiveRecord asks whether the error is retryable, translate_exception has forgotten the
    # statements prepared on the replaced connection and configured the new one, so the query runs again on
    # the same connection object. Writes and raw SQL are never marked allow_retry, so they still raise.
    module AwsRetryableQueryErrors
      # The errors raised once the wrapper has connected to a new physical connection and no transaction was
      # open on the old one. A transaction lost with the old connection raises TransactionStateUnknownError,
      # which is never retried.
      RECONNECTED_ERRORS = [
        AwsAdvancedRubyDriverWrapper::Errors::FailoverSuccessError,
        AwsAdvancedRubyDriverWrapper::Errors::ConnectionLifetimeSuccessError
      ].freeze

      private

      def retryable_query_error?(exception)
        return super unless RECONNECTED_ERRORS.any? { |error_class| exception.is_a?(error_class) }
        return false if current_transaction.invalidated?
        # ActiveRecord's own condition for reconnecting and re-running a query. Among other things, it is false
        # once the application has used the raw connection directly, since a transaction or session state set up
        # that way is unknown to ActiveRecord and would be gone on the new connection.
        return false unless reconnect_can_restore_state?

        # A transaction ActiveRecord has begun on the server is gone with the old connection, so the query must
        # not run again outside it, even if the wrapper did not see the transaction as open. Every transaction on
        # the stack counts, not only the innermost: a savepoint not yet created can sit on a begun transaction.
        case open_transactions
        when 0 then true
        when 1 then not_begun_on_server?(current_transaction)
        else false
        end
      end

      # Whether nothing in the only open transaction has run on the server yet: its BEGIN is the statement that
      # failed, or the statement did not need the transaction begun (ActiveRecord's schema queries, for example).
      # A transaction with an isolation level is excluded: some adapters set the level in a statement of its own
      # before BEGIN, and that setting is gone with the old connection, so re-running only the BEGIN would lose it.
      def not_begun_on_server?(transaction)
        !transaction.materialized? && transaction.isolation_level.nil?
      end
    end
  end
end
