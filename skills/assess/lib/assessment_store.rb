# frozen_string_literal: true

require "fileutils"
require "json"
require "time"

require_relative "assessment"
require_relative "home"

# Where assessments are recorded: one folder for each recording, in the home folder.
#
#   <home>/<KEY>/records/<recorded at>/record.json
#
# The record is the file. assessment.json and the PDF in the ticket's folder are working copies, and
# bin/assess_page prints the page again from the data a record keeps. Recording a ticket again adds a
# folder and keeps the old ones, so the history of a ticket stays readable.
#
# Folders, not a database: several sessions can record at once, and the home folder can be on a
# network share, where database locks are not safe. No two recordings write the same folder, and the
# file is written under a temporary name and then renamed, so a reader never sees half a record.
module Assess
  class AssessmentStore
    class Error < StandardError; end

    RECORDS = "records"
    FILE = "record.json"
    PATH_VARIABLE = "ASSESS_STORE"
    NAME = /\A[A-Za-z0-9][A-Za-z0-9._-]*\z/

    # ASSESS_STORE names another folder. The tests set it, so that they never touch the real home.
    def self.path(env = ENV)
      chosen = env[PATH_VARIABLE].to_s.strip
      chosen.empty? ? Home.dir(env) : File.expand_path(chosen)
    end

    def initialize(path: self.class.path)
      @path = path
    end

    # Validates first. An assessment that the page would refuse is not a record of anything.
    # The id is the record's folder below the home: <KEY>/records/<recorded at>.
    def record(project:, assessment:, decision: nil, recorded_at: Time.now.utc.iso8601)
      assessment.validate!
      data = assessment.data
      ticket = data.dig("ticket", "key").to_s
      raise Error, "the ticket key #{ticket.inspect} cannot name a folder" unless ticket.match?(NAME)

      folder = claim_folder(ticket, recorded_at.delete(":"))
      id = folder.delete_prefix("#{@path}/")
      write(File.join(folder, FILE), {
        "id" => id, "project" => project, "ticket" => ticket, "recorded_at" => recorded_at,
        "top_line" => data["top_line"], "kind" => data["kind"], "estimate" => assessment.points,
        "decision" => decision, "data_as_of" => data["data_as_of"], "data" => data,
      })
      id
    end

    # Newest first. The data is left out: a list of records does not need the whole file.
    def for_ticket(project, ticket)
      return [] unless ticket.to_s.match?(NAME)

      Dir.glob(File.join(@path, ticket, RECORDS, "*", FILE))
         .map { |file| read(file) }
         .select { |row| row["project"] == project }
         .sort_by { |row| [row["recorded_at"], row["id"]] }
         .reverse
         .map { |row| row.except("data") }
    end

    def find(id)
      ticket, records, stamp, *rest = id.to_s.split("/")
      return nil unless rest.empty? && records == RECORDS && [ticket, stamp].all? { |part| part.to_s.match?(NAME) }

      file = File.join(@path, ticket, RECORDS, stamp, FILE)
      File.file?(file) ? read(file) : nil
    end

    private

    # Dir.mkdir fails when the folder exists, so two recordings in the same second each get their own.
    def claim_folder(ticket, stamp)
      parent = File.join(@path, ticket, RECORDS)
      FileUtils.mkdir_p(parent)
      (1..).each do |n|
        folder = File.join(parent, n == 1 ? stamp : "#{stamp}-#{n}")
        begin
          Dir.mkdir(folder)
          return folder
        rescue Errno::EEXIST
          next
        end
      end
    rescue SystemCallError => e
      raise Error, "could not make a record folder for #{ticket}: #{e.message}"
    end

    def write(file, hash)
      temp = "#{file}.#{Process.pid}.tmp"
      File.write(temp, JSON.pretty_generate(hash) + "\n")
      File.rename(temp, file)
    rescue SystemCallError => e
      raise Error, "could not write #{file}: #{e.message}"
    end

    def read(file)
      JSON.parse(File.read(file))
    rescue JSON::ParserError => e
      raise Error, "#{file} is not readable JSON: #{e.message}"
    end
  end
end
