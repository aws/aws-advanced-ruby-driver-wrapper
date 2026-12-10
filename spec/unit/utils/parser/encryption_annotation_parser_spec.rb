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
require 'aws_advanced_ruby_driver_wrapper/utils/parser/encryption_annotation_parser'

RSpec.describe AwsAdvancedRubyDriverWrapper::Utils::Parser::EncryptionAnnotationParser do
  subject { described_class }

  describe '.parse_annotations' do
    it 'returns a 1-based index map for a single annotation on the second param' do
      sql = 'INSERT INTO users (name, ssn) VALUES (?, /*@encrypt:users.ssn*/ ?)'
      expect(subject.parse_annotations(sql)).to eq({ 2 => 'users.ssn' })
    end

    it 'maps multiple annotations to their correct 1-based indices' do
      sql = 'INSERT INTO users (ssn, credit_card, email) VALUES (/*@encrypt:users.ssn*/ ?, /*@encrypt:users.credit_card*/ ?, ?)'
      expect(subject.parse_annotations(sql)).to eq({ 1 => 'users.ssn', 2 => 'users.credit_card' })
    end

    it 'handles annotation in UPDATE SET clause' do
      sql = 'UPDATE users SET name = ?, ssn = /*@encrypt:users.ssn*/ ? WHERE id = ?'
      expect(subject.parse_annotations(sql)).to eq({ 2 => 'users.ssn' })
    end

    it 'returns empty hash when there are no annotations' do
      expect(subject.parse_annotations('INSERT INTO users (name, email) VALUES (?, ?)')).to eq({})
    end

    it 'handles schema-qualified column names' do
      sql = 'INSERT INTO public.users (ssn) VALUES (/*@encrypt:public.users.ssn*/ ?)'
      expect(subject.parse_annotations(sql)).to eq({ 1 => 'public.users.ssn' })
    end

    it 'handles underscores in column names' do
      sql = 'INSERT INTO users (credit_card_number) VALUES (/*@encrypt:users.credit_card_number*/ ?)'
      expect(subject.parse_annotations(sql)).to eq({ 1 => 'users.credit_card_number' })
    end

    it 'handles multiline queries' do
      sql = "INSERT INTO users (name, ssn, email)\nVALUES (\n  ?,\n  /*@encrypt:users.ssn*/ ?,\n  ?\n)"
      expect(subject.parse_annotations(sql)).to eq({ 2 => 'users.ssn' })
    end

    it 'handles INSERT...SELECT' do
      sql = 'INSERT INTO orders (user_id, payment_info, amount) SELECT id, /*@encrypt:orders.payment_info*/ ?, total FROM temp WHERE id = ?'
      expect(subject.parse_annotations(sql)).to eq({ 1 => 'orders.payment_info' })
    end

    it 'handles MySQL backtick identifiers' do
      sql = 'INSERT INTO `users` (`name`, `ssn`) VALUES (?, /*@encrypt:users.ssn*/ ?)'
      expect(subject.parse_annotations(sql)).to eq({ 2 => 'users.ssn' })
    end

    it 'handles ON DUPLICATE KEY with multiple annotations' do
      sql = 'INSERT INTO `users` (`id`, `ssn`) VALUES (?, /*@encrypt:users.ssn*/ ?) ' \
            'ON DUPLICATE KEY UPDATE `ssn` = /*@encrypt:users.ssn*/ ?'
      expect(subject.parse_annotations(sql)).to eq({ 2 => 'users.ssn', 3 => 'users.ssn' })
    end

    # pg numbers its placeholders, so the same annotation has to work in front of $n as well.
    it 'returns a 1-based index map for an annotation on a numbered placeholder' do
      sql = 'INSERT INTO users (name, ssn) VALUES ($1, /*@encrypt:users.ssn*/ $2)'
      expect(subject.parse_annotations(sql)).to eq({ 2 => 'users.ssn' })
    end

    # A numbered placeholder states its own position, so where it appears in the statement does not
    # have to match the parameter it stands for.
    it 'takes the index from the numbered placeholder rather than from its position' do
      sql = 'INSERT INTO users (ssn, name) VALUES (/*@encrypt:users.ssn*/ $2, $1)'
      expect(subject.parse_annotations(sql)).to eq({ 2 => 'users.ssn' })
    end

    it 'maps multiple numbered placeholders to their own indices' do
      sql = 'INSERT INTO users (ssn, credit_card, email) ' \
            'VALUES (/*@encrypt:users.ssn*/ $1, /*@encrypt:users.credit_card*/ $2, $3)'
      expect(subject.parse_annotations(sql)).to eq({ 1 => 'users.ssn', 2 => 'users.credit_card' })
    end

    it 'handles a numbered placeholder with more than one digit' do
      sql = "INSERT INTO users (#{Array.new(10) { |i| "c#{i}" }.join(', ')}, ssn) " \
            "VALUES (#{Array.new(10) { |i| "$#{i + 1}" }.join(', ')}, /*@encrypt:users.ssn*/ $11)"
      expect(subject.parse_annotations(sql)).to eq({ 11 => 'users.ssn' })
    end

    it 'handles an annotation on a numbered placeholder in an UPDATE SET clause' do
      sql = 'UPDATE users SET name = $1, ssn = /*@encrypt:users.ssn*/ $2 WHERE id = $3'
      expect(subject.parse_annotations(sql)).to eq({ 2 => 'users.ssn' })
    end

    it 'ignores an annotation that precedes neither placeholder style' do
      expect(subject.parse_annotations("INSERT INTO users (ssn) VALUES (/*@encrypt:users.ssn*/ '123')")).to eq({})
    end

    # Rule 2 - the annotation must precede the placeholder; one placed after it is not associated.
    it 'does not associate an annotation that follows the placeholder' do
      expect(subject.parse_annotations('INSERT INTO t (a) VALUES (? /*@encrypt:t.a*/)')).to eq({})
    end

    # Rule 4 - the opening delimiter must be exactly "/*@encrypt:"; a space after "/*" invalidates it.
    it 'does not match when there is a space after the opening comment delimiter' do
      expect(subject.parse_annotations('INSERT INTO t (a) VALUES (/* @encrypt:t.a*/ ?)')).to eq({})
    end

    # Rule 3 - the "table.column" grammar (regex [\w.]+) is not validated here; a bare column with no
    # table still parses. Whether "table.column" is well-formed is enforced downstream, not by the parser.
    it 'parses an annotation with a missing table part as-is' do
      expect(subject.parse_annotations('INSERT INTO t (ssn) VALUES (/*@encrypt:ssn*/ ?)')).to eq({ 1 => 'ssn' })
    end

    # A question mark inside a string literal is not a bind placeholder, so it must not shift the
    # count of the placeholder an annotation points at.
    it 'does not count a question mark inside a string literal' do
      sql = "INSERT INTO users (note, ssn) VALUES ('a?b', /*@encrypt:users.ssn*/ ?)"
      expect(subject.parse_annotations(sql)).to eq({ 1 => 'users.ssn' })
    end

    it 'does not count a question mark inside a double-quoted literal' do
      sql = 'UPDATE users SET note = "why? because", ssn = /*@encrypt:users.ssn*/ ? WHERE id = ?'
      expect(subject.parse_annotations(sql)).to eq({ 1 => 'users.ssn' })
    end

    # A question mark inside a comment is not a bind placeholder either.
    it 'does not count a question mark inside a block comment' do
      sql = '/* why? */ INSERT INTO users (name, ssn) SELECT ?, /*@encrypt:users.ssn*/ ?'
      expect(subject.parse_annotations(sql)).to eq({ 2 => 'users.ssn' })
    end

    it 'does not count a question mark inside a -- comment' do
      sql = "-- why?\nINSERT INTO users (name, ssn) SELECT ?, /*@encrypt:users.ssn*/ ?"
      expect(subject.parse_annotations(sql)).to eq({ 2 => 'users.ssn' })
    end

    it 'does not count a question mark inside a # comment' do
      sql = "# why?\nINSERT INTO users (name, ssn) SELECT ?, /*@encrypt:users.ssn*/ ?"
      expect(subject.parse_annotations(sql)).to eq({ 2 => 'users.ssn' })
    end

    it 'does not count a question mark inside a comment between the placeholders' do
      sql = 'INSERT INTO users (name, ssn) SELECT ? /* or? */, /*@encrypt:users.ssn*/ ?'
      expect(subject.parse_annotations(sql)).to eq({ 2 => 'users.ssn' })
    end

    # MySQL needs whitespace after a double dash for it to start a comment; without it the dashes are
    # two minus signs and the question mark after them is a placeholder.
    it 'counts a question mark after a double dash with no space' do
      sql = 'INSERT INTO users (n, ssn) SELECT 1--?, /*@encrypt:users.ssn*/ ?'
      expect(subject.parse_annotations(sql)).to eq({ 2 => 'users.ssn' })
    end

    # MySQL runs the contents of a /*! ... */ comment, so a question mark inside one is a placeholder.
    it 'counts a question mark inside an executable comment' do
      sql = 'INSERT INTO users (n, ssn) SELECT /*! ? */, /*@encrypt:users.ssn*/ ?'
      expect(subject.parse_annotations(sql)).to eq({ 2 => 'users.ssn' })
    end

    it 'ignores an annotation that is only part of a comment' do
      sql = "-- /*@encrypt:users.ssn*/ ?\nINSERT INTO users (ssn) VALUES (?)"
      expect(subject.parse_annotations(sql)).to eq({})
    end

    it 'does not count a question mark inside a block comment that never closes' do
      sql = 'INSERT INTO users (name, ssn) SELECT ?, /*@encrypt:users.ssn*/ ? /* why? '
      expect(subject.parse_annotations(sql)).to eq({ 2 => 'users.ssn' })
    end

    # Comments do not nest, so the annotation's own close ends the comment opened before it.
    it 'reads the placeholder after an annotation that closes an open block comment' do
      sql = 'INSERT INTO users (a, b, ssn) SELECT ?, ? /* note /*@encrypt:users.ssn*/ ?'
      expect(subject.parse_annotations(sql)).to eq({ 3 => 'users.ssn' })
    end

    it 'returns empty hash for nil' do
      expect(subject.parse_annotations(nil)).to eq({})
    end

    it 'returns empty hash for empty string' do
      expect(subject.parse_annotations('')).to eq({})
    end
  end

  describe '.strip_annotations' do
    it 'removes a single annotation and preserves the ? placeholder' do
      sql = 'INSERT INTO users (ssn) VALUES (/*@encrypt:users.ssn*/ ?)'
      expect(subject.strip_annotations(sql)).to eq('INSERT INTO users (ssn) VALUES (?)')
    end

    it 'removes multiple annotations' do
      sql = 'INSERT INTO users (ssn, cc) VALUES (/*@encrypt:users.ssn*/ ?, /*@encrypt:users.cc*/ ?)'
      expect(subject.strip_annotations(sql)).to eq('INSERT INTO users (ssn, cc) VALUES (?, ?)')
    end

    it 'handles extra whitespace between annotation and ?' do
      sql = 'INSERT INTO users (ssn) VALUES (/*@encrypt:users.ssn*/   ?)'
      expect(subject.strip_annotations(sql)).to eq('INSERT INTO users (ssn) VALUES (?)')
    end

    # The line break may be what ends a line comment the annotation sits in.
    it 'keeps the line break after an annotation' do
      sql = "UPDATE users SET a = ? -- /*@encrypt:users.a*/ \n, ssn = ?"
      expect(subject.strip_annotations(sql)).to eq("UPDATE users SET a = ? -- \n, ssn = ?")
    end

    it 'removes an annotation and preserves the numbered placeholder' do
      sql = 'INSERT INTO users (name, ssn) VALUES ($1, /*@encrypt:users.ssn*/ $2)'
      expect(subject.strip_annotations(sql)).to eq('INSERT INTO users (name, ssn) VALUES ($1, $2)')
    end

    # The strip pattern does not require a following placeholder, so a misplaced annotation that
    # parse_annotations would ignore is still removed from the SQL.
    it 'strips a misplaced annotation that is not followed by a placeholder' do
      sql = 'INSERT INTO t (a) VALUES (? /*@encrypt:t.a*/)'
      expect(subject.strip_annotations(sql)).to eq('INSERT INTO t (a) VALUES (? )')
    end

    it 'returns the sql unchanged when there are no annotations' do
      sql = 'INSERT INTO users (name) VALUES (?)'
      expect(subject.strip_annotations(sql)).to eq(sql)
    end

    it 'does not leave @encrypt in the result' do
      sql = 'INSERT INTO `users` (`ssn`) VALUES (/*@encrypt:users.ssn*/ ?)'
      expect(subject.strip_annotations(sql)).not_to include('@encrypt')
    end

    it 'returns nil for nil input' do
      expect(subject.strip_annotations(nil)).to be_nil
    end

    it 'returns empty string for empty input' do
      expect(subject.strip_annotations('')).to eq('')
    end
  end

  describe '.annotations?' do
    it 'returns true when an annotation is present' do
      expect(subject.annotations?('INSERT INTO users (ssn) VALUES (/*@encrypt:users.ssn*/ ?)')).to be true
    end

    it 'returns true when an annotation is on a numbered placeholder' do
      expect(subject.annotations?('INSERT INTO users (ssn) VALUES (/*@encrypt:users.ssn*/ $1)')).to be true
    end

    it 'returns false when no annotation is present' do
      expect(subject.annotations?('INSERT INTO users (name) VALUES (?)')).to be false
    end

    it 'returns false for nil' do
      expect(subject.annotations?(nil)).to be false
    end

    it 'returns false for empty string' do
      expect(subject.annotations?('')).to be false
    end
  end

  describe '.parse_annotations with multibyte characters' do
    it 'skips a ? inside a multibyte literal when finding the annotated placeholder' do
      sql = "INSERT INTO users (note, ssn) VALUES ('日本語?', /*@encrypt:users.ssn*/ ?)"
      result = subject.parse_annotations(sql)

      expect(result).to eq({ 1 => 'users.ssn' })
      expect(result[1].encoding).to eq(Encoding::UTF_8)
    end

    it 'parses a long statement with non-ASCII text' do
      sql = "INSERT INTO users (note, ssn) VALUES ('#{'日本語のテキスト<p>' * 30_000}', /*@encrypt:users.ssn*/ ?)"
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = subject.parse_annotations(sql)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      expect(result).to eq({ 1 => 'users.ssn' })
      expect(elapsed).to be < 2
    end

    it 'maps a statement with an annotation on every placeholder' do
      count = 80_000
      sql = "INSERT INTO t (c) VALUES #{Array.new(count, '(/*@encrypt:t.c*/ ?)').join(', ')}"
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = subject.parse_annotations(sql)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      expect(result.size).to eq(count)
      expect(result[count]).to eq('t.c')
      expect(elapsed).to be < 2
    end
  end

  describe 'SQL with invalid UTF-8' do
    let(:sql) { "INSERT INTO t (n, a) VALUES ('\xFF', /*@encrypt:t.a*/ ?)" }

    it 'parses annotations without raising' do
      expect(subject.parse_annotations(sql)).to eq({ 1 => 't.a' })
    end

    it 'strips annotations without raising' do
      expect(subject.strip_annotations(sql)).to eq("INSERT INTO t (n, a) VALUES ('�', ?)")
    end
  end
end
