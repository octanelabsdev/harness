# frozen_string_literal: true

require "json"
require "open3"
require "time"

require_relative "assessment"
require_relative "home"

# Where assessments are recorded: one table in a SQLite file in the home folder. It shells the
# sqlite3 command and takes no gem, so the skill installs with nothing to bundle.
#
# The row is the record. The data file and the PDF in the ticket's folder are working
# copies. A row in a local database cannot be committed by accident, and the table can answer what
# a folder of files cannot, such as how often an estimate was wrong.
#
# Recording a ticket again adds a row and keeps the old one, so the history of a ticket stays
# readable. This class creates its own table and reads and writes no other.
module Assess
  class AssessmentStore
    class Error < StandardError; end

    FILE = "assessments.db"
    PATH_VARIABLE = "ASSESS_STORE"

    SCHEMA = <<~SQL
      CREATE TABLE IF NOT EXISTS assessments (
        id          INTEGER PRIMARY KEY,
        project      TEXT NOT NULL,
        ticket      TEXT NOT NULL,
        recorded_at TEXT NOT NULL,
        top_line    TEXT NOT NULL,
        kind        TEXT,
        estimate    INTEGER,    -- story points; null when the ticket cannot be assessed
        decision    TEXT,       -- The owner's decision, quoted; null until the owner decides
        data_as_of  TEXT,
        data        TEXT NOT NULL  -- the whole assessment.json
      );

      CREATE INDEX IF NOT EXISTS idx_assessments_ticket ON assessments(project, ticket);
    SQL

    # ASSESS_STORE names another database file. The specs set it, so that they never open the
    # real store.
    def self.path(env = ENV)
      chosen = env[PATH_VARIABLE].to_s.strip
      chosen.empty? ? File.join(Home.dir(env), FILE) : File.expand_path(chosen)
    end

    def initialize(path: self.class.path)
      @path = path
      run(SCHEMA)
    end

    # Validates first. An assessment that the page would refuse is not a record of anything.
    def record(project:, assessment:, decision: nil, recorded_at: Time.now.utc.iso8601)
      assessment.validate!
      data = assessment.data
      values = [project, data.dig("ticket", "key"), recorded_at, data["top_line"], data["kind"],
                assessment.points, decision, data["data_as_of"], JSON.generate(data)]

      run(<<~SQL).strip.to_i
        INSERT INTO assessments (project, ticket, recorded_at, top_line, kind, estimate, decision, data_as_of, data)
        VALUES (#{values.map { |value| literal(value) }.join(", ")});
        SELECT last_insert_rowid();
      SQL
    end

    # Newest first. The data column is left out: a list of rows does not need the whole file.
    def for_ticket(project, ticket)
      rows("SELECT id, project, ticket, recorded_at, top_line, kind, estimate, decision, data_as_of " \
           "FROM assessments WHERE project = #{literal(project)} AND ticket = #{literal(ticket)} ORDER BY id DESC;")
    end

    def find(id)
      rows("SELECT * FROM assessments WHERE id = #{id.to_i};").first
    end

    private

    # A SQLite string literal escapes one character, the single quote, by doubling it.
    def literal(value)
      case value
      when nil then "NULL"
      when Integer then value.to_s
      else "'#{value.to_s.gsub("'", "''")}'"
      end
    end

    def run(sql, *flags)
      out, err, status = Open3.capture3("sqlite3", *flags, @path, stdin_data: sql)
      raise Error, "sqlite3: #{err.strip}" unless status.success?

      out
    rescue Errno::ENOENT
      raise Error, "sqlite3 is not installed, so nothing was recorded"
    end

    def rows(sql)
      out = run(sql, "-json")
      out.strip.empty? ? [] : JSON.parse(out)
    end
  end
end
