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
require 'aws_advanced_ruby_driver_wrapper/utils/parser/mysql_statement_analyzer'
require 'aws_advanced_ruby_driver_wrapper/utils/parser/query_type'

RSpec.describe AwsAdvancedRubyDriverWrapper::Utils::Parser::MysqlStatementAnalyzer do
  subject { described_class }

  describe '.analyze query_type' do
    it 'returns SELECT for a plain SELECT' do
      expect(subject.analyze('SELECT name, age FROM users WHERE id = ?').query_type).to eq(AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType::SELECT)
    end

    it 'returns SELECT for a backtick SELECT' do
      expect(subject.analyze('SELECT `user_id`, `email` FROM `users` WHERE `id` = ?').query_type).to eq(AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType::SELECT)
    end

    it 'returns SELECT for lowercase select' do
      expect(subject.analyze('select `name` from `users` where `id` = ?').query_type).to eq(AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType::SELECT)
    end

    it 'returns INSERT' do
      expect(subject.analyze('INSERT INTO users (name, email) VALUES (?, ?)').query_type).to eq(AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType::INSERT)
    end

    it 'returns INSERT for backtick INSERT' do
      expect(subject.analyze('INSERT INTO `users` (`name`, `email`) VALUES (?, ?)').query_type).to eq(AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType::INSERT)
    end

    it 'returns UPDATE' do
      expect(subject.analyze('UPDATE users SET name = ?, email = ? WHERE id = ?').query_type).to eq(AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType::UPDATE)
    end

    it 'returns UPDATE for backtick UPDATE' do
      expect(subject.analyze('UPDATE `users` SET `name` = ?, `email` = ? WHERE `id` = ?').query_type).to eq(AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType::UPDATE)
    end

    it 'returns DELETE' do
      expect(subject.analyze('DELETE FROM users WHERE id = ?').query_type).to eq(AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType::DELETE)
    end

    it 'returns DELETE for backtick DELETE' do
      expect(subject.analyze('DELETE FROM `users` WHERE `id` = ?').query_type).to eq(AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType::DELETE)
    end

    it 'returns CREATE for CREATE TABLE' do
      expect(subject.analyze('CREATE TABLE new_table (id INT PRIMARY KEY, name VARCHAR(100))').query_type).to eq(AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType::CREATE)
    end

    it 'returns DROP for DROP TABLE' do
      expect(subject.analyze('DROP TABLE old_table').query_type).to eq(AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType::DROP)
    end

    it 'returns UNKNOWN for unrecognized SQL' do
      expect(subject.analyze('INVALID SQL STATEMENT').query_type).to eq(AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType::UNKNOWN)
    end

    it 'returns UNKNOWN for nil' do
      expect(subject.analyze(nil).query_type).to eq(AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType::UNKNOWN)
    end

    it 'returns UNKNOWN for empty string' do
      expect(subject.analyze('').query_type).to eq(AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType::UNKNOWN)
    end

    it 'returns UNKNOWN for whitespace only' do
      expect(subject.analyze('   ').query_type).to eq(AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType::UNKNOWN)
    end
  end

  describe '.analyze tables' do
    it 'extracts table from plain SELECT' do
      expect(subject.analyze('SELECT name FROM users WHERE id = ?').tables).to include('users')
    end

    it 'strips backticks from table name' do
      expect(subject.analyze('SELECT `name` FROM `users` WHERE `id` = ?').tables).to include('users')
    end

    it 'extracts both tables from JOIN' do
      result = subject.analyze('SELECT u.name, o.total FROM users u JOIN orders o ON u.id = o.user_id WHERE u.id = ?')
      expect(result.tables).to include('users', 'orders')
    end

    it 'extracts tables from subquery' do
      result = subject.analyze('SELECT `name` FROM `users` WHERE `id` IN (SELECT `user_id` FROM `orders` WHERE `total` > ?)')
      expect(result.tables.size).to be >= 2
    end

    it 'extracts tables from UNION' do
      result = subject.analyze('SELECT `name` FROM `users` WHERE `id` = ? UNION SELECT `name` FROM `archived_users` WHERE `id` = ?')
      expect(result.tables.size).to be >= 2
    end

    it 'extracts table from INSERT' do
      expect(subject.analyze('INSERT INTO users (name, email) VALUES (?, ?)').tables).to include('users')
    end

    it 'extracts table from UPDATE' do
      expect(subject.analyze('UPDATE users SET name = ? WHERE id = ?').tables).to include('users')
    end

    it 'extracts table from DELETE' do
      expect(subject.analyze('DELETE FROM users WHERE id = ?').tables).to include('users')
    end

    it 'extracts table from CREATE TABLE' do
      expect(subject.analyze('CREATE TABLE `users` (`id` INT AUTO_INCREMENT PRIMARY KEY)').tables).to include('users')
    end

    it 'extracts table from DROP TABLE' do
      expect(subject.analyze('DROP TABLE `users`').tables).to include('users')
    end

    it 'handles double-quoted identifiers' do
      expect(subject.analyze('SELECT "name" FROM "users" WHERE "id" = ?').tables).not_to be_empty
    end
  end

  describe '.analyze columns' do
    it 'extracts columns from INSERT' do
      result = subject.analyze('INSERT INTO users (name, email) VALUES (?, ?)')
      expect(result.write_columns.map(&:column_name)).to eq(%w[name email])
    end

    it 'extracts columns from backtick INSERT' do
      result = subject.analyze('INSERT INTO `users` (`name`, `email`, `ssn`) VALUES (?, ?, ?)')
      expect(result.write_columns.map(&:column_name)).to eq(%w[name email ssn])
    end

    # Every row is reported, not just the first. A caller that encrypts a column has to know about
    # the parameters of rows two onwards as well, or it would send them in the clear.
    it 'reports a column of a multi-row INSERT once per row, with the parameter of that row' do
      result = subject.analyze('INSERT INTO `users` (`name`, `email`) VALUES (?, ?), (?, ?)')

      expect(result.write_columns.map(&:column_name)).to eq(%w[name email name email])
      expect(result.write_columns.map(&:parameter_index)).to eq([1, 2, 3, 4])
    end

    it 'extracts SET columns from UPDATE (only ? params)' do
      result = subject.analyze('UPDATE users SET name = ?, email = ? WHERE id = ?')
      expect(result.write_columns.map(&:column_name)).to eq(%w[name email])
    end

    it 'extracts SET columns from backtick UPDATE' do
      result = subject.analyze('UPDATE `users` SET `name` = ?, `email` = ? WHERE `id` = ?')
      expect(result.write_columns.size).to eq(2)
    end

    it 'extracts a single SET column from UPDATE' do
      result = subject.analyze('UPDATE customers SET name = ? WHERE id = ?')
      expect(result.write_columns.map(&:column_name)).to eq(['name'])
    end

    it 'extracts multiple SET columns from UPDATE' do
      result = subject.analyze('UPDATE products SET name = ?, price = ?, description = ? WHERE category = ?')
      expect(result.write_columns.map(&:column_name)).to eq(%w[name price description])
    end
  end

  describe '.analyze where_columns' do
    it 'extracts WHERE column from SELECT' do
      result = subject.analyze('SELECT name FROM users WHERE id = ?')
      expect(result.where_columns.map(&:column_name)).to include('id')
    end

    it 'extracts multiple WHERE columns' do
      result = subject.analyze('SELECT ssn, email FROM users WHERE name = ? AND age = ?')
      expect(result.where_columns.map(&:column_name)).to include('name', 'age')
    end

    it 'extracts WHERE columns from complex expression' do
      result = subject.analyze('SELECT `name` FROM `users` WHERE `age` > ? AND (`status` = ? OR `role` = ?)')
      expect(result.where_columns.size).to be >= 3
    end

    it 'returns empty where_columns when no ? in WHERE' do
      result = subject.analyze("SELECT ssn FROM users WHERE name = 'John'")
      expect(result.where_columns).to be_empty
    end

    it 'does not include WHERE columns in the UPDATE columns list' do
      result = subject.analyze('UPDATE users SET ssn = ?, email = ? WHERE id = ?')
      expect(result.write_columns.map(&:column_name)).to eq(%w[ssn email])
    end

    it 'extracts column from LIKE' do
      result = subject.analyze('SELECT name FROM users WHERE name LIKE ?')
      expect(result.where_columns.map(&:column_name)).to eq(['name'])
    end

    it 'extracts column from NOT LIKE' do
      result = subject.analyze('SELECT name FROM users WHERE name NOT LIKE ?')
      expect(result.where_columns.map(&:column_name)).to eq(['name'])
    end

    it 'extracts column from BETWEEN as two entries' do
      result = subject.analyze('SELECT name FROM users WHERE age BETWEEN ? AND ?')
      expect(result.where_columns.map(&:column_name)).to eq(%w[age age])
    end

    it 'extracts column from NOT BETWEEN as two entries' do
      result = subject.analyze('SELECT name FROM users WHERE age NOT BETWEEN ? AND ?')
      expect(result.where_columns.map(&:column_name)).to eq(%w[age age])
    end

    it 'preserves positional order across mixed operators' do
      result = subject.analyze('SELECT * FROM users WHERE name LIKE ? AND age BETWEEN ? AND ? AND status = ?')
      expect(result.where_columns.map(&:column_name)).to eq(%w[name age age status])
    end

    it 'returns empty where_columns for IS NULL (no ? parameter)' do
      result = subject.analyze('SELECT name FROM users WHERE deleted_at IS NULL')
      expect(result.where_columns).to be_empty
    end

    # An IN list binds one parameter per placeholder, so each is reported with its own index rather
    # than the whole list counting as a single parameter.
    it 'reports one entry per placeholder of an IN list, each with its own parameter index' do
      result = subject.analyze('SELECT * FROM users WHERE name IN (?, ?, ?)')
      expect(result.where_columns.map { |c| [c.column_name, c.parameter_index] })
        .to eq([['name', 1], ['name', 2], ['name', 3]])
    end

    # A parameter after a multi-value IN must keep its true position, not be shifted onto an earlier
    # parameter's slot: here status is the fourth parameter, not the second.
    it 'numbers a parameter after an IN list by its true position' do
      result = subject.analyze('SELECT * FROM users WHERE name IN (?, ?, ?) AND status = ?')
      expect(result.where_columns.map { |c| [c.column_name, c.parameter_index] })
        .to eq([['name', 1], ['name', 2], ['name', 3], ['status', 4]])
    end

    # A SELECT-list parameter comes before the WHERE clause, so the WHERE parameter is numbered after
    # it rather than from one.
    it 'numbers a WHERE parameter after parameters that precede the clause' do
      result = subject.analyze('SELECT ? AS tag FROM users WHERE ssn = ?')
      expect(result.where_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['ssn', 2]])
    end

    # An UPDATE's SET assignments are bound before its WHERE predicates, so the WHERE parameter is
    # numbered after them.
    it 'numbers an UPDATE WHERE parameter after its SET parameters' do
      result = subject.analyze('UPDATE users SET name = ?, email = ? WHERE ssn = ?')
      expect(result.where_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['ssn', 3]])
    end

    # The column can sit on either side of the operator; a parameter on the left maps just the same.
    it 'extracts a WHERE column when the parameter is on the left of the operator' do
      result = subject.analyze('SELECT * FROM users WHERE ? = ssn')
      expect(result.where_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['ssn', 1]])
    end

    # A trailing-clause keyword inside a string literal must not end the WHERE clause early, or a
    # predicate after the literal is dropped and its parameter miscounted.
    it 'does not end the WHERE clause at a LIMIT inside a string literal' do
      result = subject.analyze("SELECT * FROM users WHERE note = 'end LIMIT 1' AND ssn = ?")
      expect(result.where_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['ssn', 1]])
    end

    it 'does not end the WHERE clause at an ORDER BY inside a string literal' do
      result = subject.analyze("SELECT * FROM users WHERE note = 'a ORDER BY b' AND ssn = ?")
      expect(result.where_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['ssn', 1]])
    end
  end

  describe '.analyze for_update' do
    it 'returns true for FOR UPDATE' do
      expect(subject.analyze('SELECT * FROM users WHERE id = 1 FOR UPDATE').for_update).to be true
    end

    it 'returns true for FOR SHARE' do
      expect(subject.analyze('SELECT * FROM users FOR SHARE').for_update).to be true
    end

    it 'returns true for FOR NO KEY UPDATE' do
      expect(subject.analyze('SELECT * FROM users FOR NO KEY UPDATE').for_update).to be true
    end

    it 'returns true for FOR KEY SHARE' do
      expect(subject.analyze('SELECT * FROM users FOR KEY SHARE').for_update).to be true
    end

    it 'returns false for a plain SELECT' do
      expect(subject.analyze('SELECT * FROM users WHERE id = 1').for_update).to be false
    end

    it 'returns false for INSERT' do
      expect(subject.analyze('INSERT INTO users (name) VALUES (?)').for_update).to be false
    end
  end

  describe 'MySQL-specific syntax' do
    it 'handles LIMIT' do
      result = subject.analyze('SELECT `name` FROM `users` WHERE `active` = ? LIMIT 10')
      expect(result.query_type).to eq(AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType::SELECT)
      expect(result.tables).to include('users')
    end

    it 'handles LIMIT OFFSET' do
      result = subject.analyze('SELECT `name` FROM `users` WHERE `active` = ? LIMIT 10 OFFSET 20')
      expect(result.query_type).to eq(AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType::SELECT)
    end

    it 'handles GROUP BY' do
      result = subject.analyze('SELECT `department`, COUNT(*) FROM `employees` WHERE `active` = ? GROUP BY `department`')
      expect(result.tables).to include('employees')
    end

    it 'handles HAVING' do
      result = subject.analyze('SELECT `department`, COUNT(*) as cnt FROM `employees` GROUP BY `department` HAVING cnt > ?')
      expect(result.query_type).to eq(AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType::SELECT)
    end

    it 'handles ON DUPLICATE KEY UPDATE' do
      result = subject.analyze('INSERT INTO `users` (`id`, `name`) VALUES (?, ?) ON DUPLICATE KEY UPDATE `name` = ?')
      expect(result.query_type).to eq(AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType::INSERT)
      expect(result.tables).to include('users')
    end

    it 'handles reserved keyword as backtick column' do
      result = subject.analyze('SELECT `order`, `date` FROM `orders` WHERE `id` = ?')
      expect(result.query_type).to eq(AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType::SELECT)
      expect(result.tables).to include('orders')
    end

    it 'handles mixed quoting' do
      result = subject.analyze('SELECT `name`, email FROM users WHERE `id` = ?')
      expect(result.query_type).to eq(AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType::SELECT)
      expect(result.tables).to include('users')
    end
  end

  # A caller that substitutes a parameter has to know which parameter fills which column, and has to
  # know when a column is filled by something it cannot substitute at all.
  describe '.analyze write columns' do
    let(:query_type) { AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType }

    it 'pairs a column with the parameter that fills it, not with its position' do
      result = subject.analyze("INSERT INTO users (name, email, ssn) VALUES (?, 'x@y.z', ?)")

      expect(result.write_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['name', 1], ['ssn', 2]])
      expect(result.unbound_write_columns.map(&:column_name)).to eq(['email'])
    end

    it 'reads the SET form of an INSERT' do
      result = subject.analyze('INSERT INTO users SET name = ?, ssn = ?')

      expect(result.query_type).to eq(query_type::INSERT)
      expect(result.write_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['name', 1], ['ssn', 2]])
    end

    it 'reads a REPLACE as an INSERT' do
      result = subject.analyze('REPLACE INTO users (name, ssn) VALUES (?, ?)')

      expect(result.query_type).to eq(query_type::INSERT)
      expect(result.write_columns.map(&:column_name)).to eq(%w[name ssn])
    end

    it 'reports the assignments of an upsert as well as its values' do
      result = subject.analyze('INSERT INTO users (name, ssn) VALUES (?, ?) ON DUPLICATE KEY UPDATE ssn = ?')

      expect(result.write_columns.map { |c| [c.column_name, c.parameter_index] })
        .to eq([['name', 1], ['ssn', 2], ['ssn', 3]])
    end

    # A WHERE inside a string value assigned in the SET clause must not be read as the start of the
    # WHERE clause, or the assignments after it are dropped.
    it 'does not end the SET clause at a WHERE inside a string literal' do
      result = subject.analyze("UPDATE users SET note = 'say WHERE now', ssn = ? WHERE id = ?")

      expect(result.write_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['ssn', 1]])
      expect(result.where_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['id', 2]])
      expect(result.write_columns_complete).to be(true)
    end

    # A semicolon inside a string value is not the statement terminator, so the SET clause runs past it.
    it 'does not end the SET clause at a semicolon inside a string literal' do
      result = subject.analyze("UPDATE users SET note = 'a;b', ssn = ? WHERE id = ?")

      expect(result.write_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['ssn', 1]])
      expect(result.where_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['id', 2]])
      expect(result.write_columns_complete).to be(true)
    end

    it 'reports an INSERT with no column list as not enumerable' do
      result = subject.analyze('INSERT INTO users VALUES (?, ?)')

      expect(result.write_columns).to be_empty
      expect(result.write_columns_complete).to be(false)
      expect(result.tables).to include('users')
    end

    it 'reports an INSERT from a SELECT as not enumerable' do
      result = subject.analyze('INSERT INTO users (name, ssn) SELECT name, ssn FROM imported')

      expect(result.write_columns).to be_empty
      expect(result.write_columns_complete).to be(false)
    end

    it 'reports an expression around a parameter as a value it cannot substitute' do
      result = subject.analyze('UPDATE users SET ssn = upper(?) WHERE name = ?')

      expect(result.write_columns).to be_empty
      expect(result.unbound_write_columns.map(&:column_name)).to eq(['ssn'])
    end

    it 'passes over a column set to NULL' do
      result = subject.analyze('INSERT INTO users (name, ssn) VALUES (?, NULL)')

      expect(result.unbound_write_columns).to be_empty
      expect(result.write_columns_complete).to be(true)
    end

    # MySQL lets the target of an assignment carry a qualifier, and what it carries is as often an
    # alias as the table's own name. Reporting the qualifier as part of the column name leaves a
    # column nobody can look up, and the parameter that fills it then goes to the database as it is.
    it 'reads the column of a qualified assignment without its qualifier' do
      ['UPDATE users u SET u.ssn = ? WHERE u.id = ?',
       'UPDATE users AS u SET u.ssn = ? WHERE u.id = ?',
       'UPDATE users SET users.ssn = ? WHERE id = ?',
       'UPDATE users SET `users`.`ssn` = ? WHERE id = ?',
       'UPDATE mydb.users SET mydb.users.ssn = ? WHERE id = ?'].each do |sql|
        result = subject.analyze(sql)

        expect(result.write_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['ssn', 1]]), "for #{sql}"
      end
    end

    it 'reads a qualified column of an INSERT column list without its qualifier' do
      result = subject.analyze('INSERT INTO users (users.name, users.ssn) VALUES (?, ?)')

      expect(result.write_columns.map(&:column_name)).to eq(%w[name ssn])
    end

    it 'reports a qualified column it cannot substitute a value for without its qualifier' do
      result = subject.analyze('UPDATE users u SET u.ssn = upper(?) WHERE u.id = ?')

      expect(result.unbound_write_columns.map(&:column_name)).to eq(['ssn'])
    end

    # A dot inside a quoted identifier is part of the name, not a qualifier in front of it.
    it 'keeps a column whose own name contains a dot' do
      result = subject.analyze('UPDATE users SET `a.b` = ? WHERE id = ?')

      expect(result.write_columns.map(&:column_name)).to eq(['a.b'])
    end

    # A comma inside a quoted value is part of the value, not a separator between two of them.
    it 'does not split a value on a comma inside a string' do
      result = subject.analyze("INSERT INTO users (name, ssn) VALUES ('Doe, Jo', ?)")

      expect(result.write_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['ssn', 1]])
      expect(result.unbound_write_columns.map(&:column_name)).to eq(['name'])
    end
  end

  # A comment is not part of the statement, so a question mark, comma, parenthesis or keyword inside
  # one must not change which parameter fills which column.
  describe '.analyze with comments' do
    def bound(result) = result.write_columns.map { |c| [c.column_name, c.parameter_index] }

    it 'does not count a question mark inside a block comment in a value' do
      result = subject.analyze('INSERT INTO users (name, ssn) VALUES (/* why? */ ?, ?)')

      expect(bound(result)).to eq([['name', 1], ['ssn', 2]])
      expect(result.unbound_write_columns).to be_empty
    end

    it 'does not count a question mark inside a -- comment in a value' do
      result = subject.analyze("INSERT INTO users (name, ssn) VALUES (? -- why?\n, ?)")

      expect(bound(result)).to eq([['name', 1], ['ssn', 2]])
    end

    it 'does not count a question mark inside a # comment in a value' do
      result = subject.analyze("INSERT INTO users (name, ssn) VALUES (? # why?\n, ?)")

      expect(bound(result)).to eq([['name', 1], ['ssn', 2]])
    end

    it 'does not split a value on a comma inside a comment' do
      result = subject.analyze('INSERT INTO users (name, ssn) VALUES (? /* a, b */, ?)')

      expect(bound(result)).to eq([['name', 1], ['ssn', 2]])
      expect(result.write_columns_complete).to be(true)
    end

    it 'does not close a value list at a parenthesis inside a comment' do
      result = subject.analyze('INSERT INTO users (name, ssn) VALUES (? /* ) */, ?)')

      expect(bound(result)).to eq([['name', 1], ['ssn', 2]])
    end

    it 'does not count a question mark inside a comment in a SET clause' do
      result = subject.analyze('UPDATE users SET note = ? /* who? */, ssn = ? WHERE id = ?')

      expect(bound(result)).to eq([['note', 1], ['ssn', 2]])
      expect(result.where_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['id', 3]])
    end

    it 'does not end the SET clause at a WHERE inside a comment' do
      result = subject.analyze('UPDATE users SET note = ? /* WHERE */, ssn = ? WHERE id = ?')

      expect(bound(result)).to eq([['note', 1], ['ssn', 2]])
      expect(result.where_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['id', 3]])
    end

    it 'does not read a predicate inside a comment in a WHERE clause' do
      result = subject.analyze('SELECT ssn FROM users WHERE /* ssn = ? */ id = ?')

      expect(result.where_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['id', 1]])
    end

    it 'counts a question mark after a double dash with no space' do
      result = subject.analyze('INSERT INTO users (n, ssn) VALUES (1--?, ?)')

      expect(bound(result)).to eq([['ssn', 2]])
    end

    it 'reads the contents of an executable comment as part of the statement' do
      result = subject.analyze('INSERT INTO users (n, ssn) VALUES (/*! ? */, ?)')

      expect(bound(result)).to eq([['n', 1], ['ssn', 2]])
    end

    # MySQL runs a versioned executable comment only on a server of that version or later; on an
    # older one it is an ordinary comment, and a question mark inside it is not a placeholder.
    context 'with a versioned executable comment' do
      let(:sql) { 'INSERT INTO users (name, ssn) VALUES (? /*!80030 + ? */, ?)' }

      it 'counts its question mark on a server that runs it' do
        result = subject.analyze(sql, server_version: 80_039)

        expect(bound(result)).to eq([['ssn', 3]])
      end

      it 'does not count its question mark on a server too old to run it' do
        result = subject.analyze(sql, server_version: 80_028)

        expect(bound(result)).to eq([['name', 1], ['ssn', 2]])
        expect(result.write_columns_complete).to be(true)
      end

      it 'counts its question mark when the server version is not known' do
        expect(bound(subject.analyze(sql))).to eq([['ssn', 3]])
      end

      # The comment's markers are not part of the statement, so the INSERT is read past them whether
      # or not the server runs what is between them.
      it 'reads an INSERT with a versioned modifier between its keyword and INTO' do
        modifier = 'INSERT /*!50000 IGNORE */ INTO users (name, ssn) VALUES (?, ?)'

        [nil, 40_000, 80_039].each do |server_version|
          result = subject.analyze(modifier, server_version: server_version)

          expect(result.tables).to eq(['users'])
          expect(bound(result)).to eq([['name', 1], ['ssn', 2]])
        end
      end
    end

    # MySQL does not read -- followed by /* as a comment, so the placeholder after the block comment
    # is still part of the statement once the block comment is gone.
    it 'does not start a comment at a double dash in front of a block comment' do
      result = subject.analyze('UPDATE users SET name = 0--/**/?, ssn = ? WHERE id = 1')

      expect(bound(result)).to eq([['ssn', 2]])
    end

    it 'reports a value list whose comment never closes as not enumerable' do
      result = subject.analyze('INSERT INTO users (name, ssn) VALUES (?, ? /* )')

      expect(result.write_columns).to be_empty
      expect(result.write_columns_complete).to be(false)
    end

    it 'reads an INSERT with an optimizer hint after its keyword' do
      result = subject.analyze('INSERT /*+ SET_VAR(sort_buffer_size=16M) */ INTO users (name, ssn) VALUES (?, ?)')

      expect(result.tables).to eq(['users'])
      expect(bound(result)).to eq([['name', 1], ['ssn', 2]])
    end

    it 'reads an UPDATE with a comment between its keyword and its table' do
      result = subject.analyze('UPDATE /* nightly */ users SET ssn = ? WHERE id = ?')

      expect(result.tables).to eq(['users'])
      expect(bound(result)).to eq([['ssn', 1]])
    end

    it 'reads an INSERT with comments around its column list, values and upsert clause' do
      result = subject.analyze('INSERT INTO users /* t */ (name /* ) */, ssn) /* v */ VALUES (?, ?) ' \
                               '/* c */ ON DUPLICATE KEY UPDATE ssn = ?')

      expect(bound(result)).to eq([['name', 1], ['ssn', 2], ['ssn', 3]])
      expect(result.write_columns_complete).to be(true)
    end

    it 'reads assignments and predicates with comments inside them' do
      result = subject.analyze('UPDATE users SET /* c */ ssn /* c */ = ? WHERE ssn = /* c */ ?')

      expect(bound(result)).to eq([['ssn', 1]])
      expect(result.where_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['ssn', 2]])
    end

    it 'does not read a trailing comment as more of the statement' do
      result = subject.analyze('INSERT INTO users (name, ssn) VALUES (?, ?) -- trailing = ?')

      expect(bound(result)).to eq([['name', 1], ['ssn', 2]])
      expect(result.write_columns_complete).to be(true)
    end
  end

  # MySQL lets an UPDATE write more than one table at once, and an assignment then belongs to whichever
  # of them its qualifier names. Attributing one to the first table named would be a guess, and a
  # caller that acts on the answer needs the difference between an answer and a guess.
  describe '.analyze an UPDATE of more than one table' do
    let(:query_type) { AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType }

    it 'reports every table it names and attributes no column to any of them' do
      result = subject.analyze('UPDATE users u JOIN accounts a ON a.uid = u.id SET a.ssn = ? WHERE u.id = ?')

      expect(result.query_type).to eq(query_type::UPDATE)
      expect(result.tables).to eq(%w[users accounts])
      expect(result.write_columns).to be_empty
      expect(result.write_columns_complete).to be(false)
    end

    it 'reads the tables however the references are joined' do
      ['UPDATE users, accounts SET accounts.ssn = ? WHERE users.id = accounts.uid',
       'UPDATE users u LEFT JOIN accounts a ON a.uid = u.id SET a.ssn = ?',
       'UPDATE users u INNER JOIN accounts a ON a.uid = u.id SET a.ssn = ?',
       'update `mydb`.`users` u straight_join accounts a on a.uid = u.id set a.ssn = ?'].each do |sql|
        result = subject.analyze(sql)

        expect(result.tables.map { |table| table.split('.').last }).to eq(%w[users accounts]), "for #{sql}"
        expect(result.write_columns).to(be_empty, "for #{sql}")
        expect(result.write_columns_complete).to(be(false), "for #{sql}")
      end
    end

    # Which table it sits in is what is unknown here, not which column it is.
    it 'reports a column it cannot substitute a value for without a table' do
      result = subject.analyze('UPDATE users u JOIN accounts a ON a.uid = u.id SET a.ssn = upper(?)')

      expect(result.unbound_write_columns.map { |c| [c.table_name, c.column_name] }).to eq([[nil, 'ssn']])
    end

    # A reference this cannot read leaves the tables it does read to be acted on, rather than a guess
    # at the one it could not.
    it 'reports only the tables it could read' do
      result = subject.analyze('UPDATE users u JOIN (SELECT id FROM t) d ON d.id = u.id SET u.ssn = ?')

      expect(result.tables).to eq(['users'])
      expect(result.write_columns_complete).to be(false)
    end

    it 'still reads an UPDATE of one table under an alias' do
      result = subject.analyze('UPDATE users u SET u.ssn = ? WHERE u.id = ?')

      expect(result.tables).to eq(['users'])
      expect(result.write_columns.map { |c| [c.table_name, c.column_name, c.parameter_index] }).to eq([['users', 'ssn', 1]])
      expect(result.write_columns_complete).to be(true)
    end
  end

  # The modifiers MySQL accepts in front of the table say how the statement behaves, not what it
  # writes. Stopping at one of them would leave the table unread, and a statement whose table is
  # unknown is one whose parameters go to the database as they are.
  describe '.analyze past the modifiers of a statement' do
    let(:query_type) { AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType }

    it 'reads the table of an UPDATE past its modifiers' do
      ['UPDATE LOW_PRIORITY users SET ssn = ? WHERE id = ?',
       'UPDATE IGNORE users SET ssn = ? WHERE id = ?',
       'UPDATE LOW_PRIORITY IGNORE users SET ssn = ? WHERE id = ?',
       'update low_priority ignore users set ssn = ? where id = ?'].each do |sql|
        result = subject.analyze(sql)

        expect(result.query_type).to eq(query_type::UPDATE), "for #{sql}"
        expect(result.tables).to(eq(['users']), "for #{sql}")
        expect(result.write_columns.map { |c| [c.column_name, c.parameter_index] }).to(eq([['ssn', 1]]), "for #{sql}")
      end
    end

    it 'reads the table and columns of an INSERT past its modifiers' do
      ['INSERT LOW_PRIORITY INTO users (name, ssn) VALUES (?, ?)',
       'INSERT HIGH_PRIORITY INTO users (name, ssn) VALUES (?, ?)',
       'INSERT DELAYED INTO users (name, ssn) VALUES (?, ?)',
       'INSERT LOW_PRIORITY IGNORE INTO users (name, ssn) VALUES (?, ?)',
       'REPLACE LOW_PRIORITY INTO users (name, ssn) VALUES (?, ?)',
       'insert delayed ignore into users (name, ssn) values (?, ?)'].each do |sql|
        result = subject.analyze(sql)

        expect(result.query_type).to eq(query_type::INSERT), "for #{sql}"
        expect(result.tables).to(eq(['users']), "for #{sql}")
        expect(result.write_columns.map { |c| [c.column_name, c.parameter_index] })
          .to(eq([['name', 1], ['ssn', 2]]), "for #{sql}")
      end
    end

    it 'reads the SET form of an INSERT past its modifiers' do
      result = subject.analyze('INSERT HIGH_PRIORITY INTO users SET name = ?, ssn = ?')

      expect(result.tables).to eq(['users'])
      expect(result.write_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['name', 1], ['ssn', 2]])
    end
  end

  # The keyword that says what a statement does is not always the first thing in the text. Query
  # instrumentation prepends a comment, and MySQL accepts a WITH clause in front of a statement that
  # writes as readily as in front of one that reads. Reading either as an unrecognized statement
  # would leave a write looking like a read, and its parameters would go to the database as they are.
  describe '.analyze past what precedes the keyword' do
    let(:query_type) { AwsAdvancedRubyDriverWrapper::Utils::Parser::QueryType }

    it 'reads an INSERT behind a block comment' do
      result = subject.analyze('/* app:checkout,controller:orders */ INSERT INTO users (name, ssn) VALUES (?, ?)')

      expect(result.query_type).to eq(query_type::INSERT)
      expect(result.tables).to include('users')
      expect(result.write_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['name', 1], ['ssn', 2]])
    end

    it 'reads an UPDATE behind a line comment' do
      result = subject.analyze("-- audit\nUPDATE users SET ssn = ? WHERE id = ?")

      expect(result.query_type).to eq(query_type::UPDATE)
      expect(result.write_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['ssn', 1]])
    end

    it 'reads an INSERT behind a hash comment' do
      result = subject.analyze("# audit\nINSERT INTO users SET name = ?, ssn = ?")

      expect(result.query_type).to eq(query_type::INSERT)
      expect(result.write_columns.map(&:column_name)).to eq(%w[name ssn])
    end

    it 'reads an INSERT behind a common table expression' do
      result = subject.analyze('WITH recent AS (SELECT 1) INSERT INTO users (name, ssn) VALUES (?, ?)')

      expect(result.query_type).to eq(query_type::INSERT)
      expect(result.tables).to eq(['users'])
      expect(result.write_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['name', 1], ['ssn', 2]])
    end

    it 'reads an UPDATE behind a recursive common table expression that names its columns' do
      result = subject.analyze('WITH RECURSIVE t (a) AS (SELECT 1) UPDATE users SET ssn = ? WHERE id = ?')

      expect(result.query_type).to eq(query_type::UPDATE)
      expect(result.write_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['ssn', 1]])
    end

    it 'reads an INSERT behind several common table expressions' do
      result = subject.analyze('WITH a AS (SELECT 1), b AS (SELECT 2) INSERT INTO users (ssn) VALUES (?)')

      expect(result.query_type).to eq(query_type::INSERT)
      expect(result.write_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['ssn', 1]])
    end

    # A parameter of the common table expression is bound before the ones the statement writes, so
    # the numbering the caller sees starts past it.
    it 'counts the bind parameters of the common table expression before the ones it writes' do
      result = subject.analyze('WITH t AS (SELECT ? AS a) INSERT INTO users (name, ssn) VALUES (?, ?)')

      expect(result.write_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['name', 2], ['ssn', 3]])
    end

    it 'still reads the tables a common table expression reads on a SELECT' do
      result = subject.analyze('WITH t AS (SELECT * FROM audit) SELECT ssn FROM users WHERE id = ?')

      expect(result.query_type).to eq(query_type::SELECT)
      expect(result.tables).to include('users', 'audit')
    end

    # Nothing is guessed from a clause that would not come apart: what the statement is, and which
    # parameter fills which column, both depend on reading the clause through.
    it 'reports a statement behind a clause it cannot read as unknown' do
      result = subject.analyze('WITH t AS (SELECT ((( INSERT INTO users (ssn) VALUES (?)')

      expect(result.query_type).to eq(query_type::UNKNOWN)
      expect(result.tables).to be_empty
      expect(result.write_columns_complete).to be(false)
    end
  end

  describe '.analyze with multibyte characters' do
    it 'binds placeholders around multibyte literals to the right columns' do
      result = subject.analyze("INSERT INTO users (note, ssn) VALUES ('日本語の, ?テキスト', ?)")

      expect(result.write_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['ssn', 1]])
    end

    it 'returns non-ASCII quoted names as UTF-8' do
      result = subject.analyze('UPDATE `ユーザー` SET `番号` = ? WHERE `名前` = ?')

      expect(result.tables).to eq(['ユーザー'])
      expect(result.write_columns.map(&:column_name)).to eq(['番号'])
      expect(result.where_columns.map(&:column_name)).to eq(['名前'])
      names = result.tables + (result.write_columns + result.where_columns).map(&:column_name)
      expect(names.map(&:encoding).uniq).to eq([Encoding::UTF_8])
    end

    it 'does not read a keyword written straight before a multibyte name as a keyword' do
      # MySQL reads FOR UPDATE名前 as FOR followed by the name UPDATE名前.
      expect(subject.analyze('SELECT a FROM t FOR UPDATE名前').for_update).to be(false)
      expect(subject.analyze('SELECT a FROM t FOR UPDATE 名前').for_update).to be(true)
    end

    it 'does not read -- followed by a C1 control character as a comment' do
      # MySQL reads 1 --\u0085 as 1 minus minus a name that starts with U+0085.
      result = subject.analyze("INSERT INTO users (n, ssn) VALUES (1 --\u0085, ?)")

      expect(result.write_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['ssn', 1]])
    end

    it 'reads Shift_JIS SQL by its characters, not its bytes' do
      # The second byte of 表 in Shift_JIS is 0x5C, a backslash, which must not escape the closing quote.
      sql = "INSERT INTO users (note, ssn) VALUES ('表', ?)".encode(Encoding::Shift_JIS)

      expect(subject.analyze(sql).write_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['ssn', 1]])
    end

    it 'analyzes a long statement with non-ASCII text' do
      sql = "INSERT INTO users (note, ssn) VALUES ('#{'日本語のテキスト<p>' * 30_000}', ?)"
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = subject.analyze(sql)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      expect(result.write_columns.map(&:column_name)).to eq(['ssn'])
      expect(elapsed).to be < 2
    end
  end

  describe '.analyze of long lists' do
    def timed
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = yield
      [result, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started]
    end

    it 'reads a long multi-row INSERT' do
      rows = 20_000
      sql = "INSERT INTO t (a, b) VALUES #{Array.new(rows, "(?, 'x')").join(', ')}"
      result, elapsed = timed { subject.analyze(sql) }

      expect(result.write_columns.size).to eq(rows)
      expect(result.write_columns.last.parameter_index).to eq(rows)
      expect(elapsed).to be < 2
    end

    it 'reads a long WITH list' do
      ctes = Array.new(20_000) { |i| "c#{i} AS (SELECT ?)" }.join(', ')
      result, elapsed = timed { subject.analyze("WITH #{ctes} INSERT INTO t (a) VALUES (?)") }

      expect(result.write_columns.map(&:parameter_index)).to eq([20_001])
      expect(elapsed).to be < 2
    end

    it 'numbers the parameters of a long WHERE clause' do
      predicates = Array.new(20_000) { |i| i.even? ? "c#{i} = ?" : "c#{i} BETWEEN ? AND ?" }.join(' AND ')
      result, elapsed = timed { subject.analyze("SELECT * FROM t WHERE #{predicates}") }

      expect(result.where_columns.size).to eq(30_000)
      expect(result.where_columns.last.parameter_index).to eq(30_000)
      expect(elapsed).to be < 2
    end

    it 'reads nothing of a value list with a literal that never closes after its rows' do
      result = subject.analyze("INSERT INTO t (a) VALUES (?) ON DUPLICATE KEY UPDATE a = 'x")

      expect(result.write_columns).to be_empty
      expect(result.write_columns_complete).to be(false)
    end
  end

  it 'analyzes SQL with invalid UTF-8 without raising' do
    result = subject.analyze("INSERT INTO t (n, a) VALUES ('\xFF', ?)")

    expect(result.write_columns.map { |c| [c.column_name, c.parameter_index] }).to eq([['a', 1]])
  end
end
