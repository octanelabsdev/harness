# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "tmpdir"
require "minitest/autorun"

require_relative "../../lib/assessment_store"

# Every example here writes to a scratch folder. None may touch the real home folder, and the after
# hook fails any example after which the records there have changed.
describe(Assess::AssessmentStore) do
  let(:toolkit) { File.expand_path("../..", __dir__) }
  let(:fixture) { File.join(toolkit, "example", "assessment.json") }
  let(:data) { JSON.parse(File.read(fixture)) }
  let(:dir) { Dir.mktmpdir("assessment-store-test") }
  let(:scratch) { File.join(dir, "store") }
  let(:store) { Assess::AssessmentStore.new(path: scratch) }

  def real_store_state
    home = Assess::AssessmentStore.path({})
    Dir.glob(File.join(home, "*", "records", "*", "record.json")).sort.map { |file| [file, File.mtime(file)] }
  end

  before { @real_store_before = real_store_state }

  after do
    FileUtils.remove_entry(dir, true)
    assert_equal(@real_store_before, real_store_state, "the test changed the records in #{Assess::AssessmentStore.path({})}")
  end

  def assessment(hash = data)
    Assess::Assessment.new(hash)
  end

  def rows
    Dir.glob(File.join(scratch, "*", "records", "*", "record.json")).sort.map { |file| JSON.parse(File.read(file)) }
  end

  describe "#record" do
    it "returns the id of the folder it wrote, which names the ticket and the time" do
      assert_equal("DS-0000/records/2026-12-13T100000Z",
                   store.record(project: "acme", assessment: assessment, recorded_at: "2026-12-13T10:00:00Z"))
    end

    it "writes the ticket, the top line, the kind, the estimate and the date of the data" do
      store.record(project: "acme", assessment: assessment, decision: "Build less.", recorded_at: "2026-12-13T10:00:00Z")

      assert_equal({
        "id" => "DS-0000/records/2026-12-13T100000Z", "project" => "acme", "ticket" => "DS-0000",
        "recorded_at" => "2026-12-13T10:00:00Z", "top_line" => "not_ready", "kind" => "adds", "estimate" => 5,
        "decision" => "Build less.", "data_as_of" => "December 2, 2026",
      }, rows.first.except("data"))
    end

    it "keeps the whole data file, quotes included" do
      store.record(project: "acme", assessment: assessment)

      assert_equal(data, rows.first["data"])
    end

    it "leaves no temporary file behind" do
      store.record(project: "acme", assessment: assessment)

      assert_equal(["record.json"], Dir.children(Dir.glob(File.join(scratch, "DS-0000", "records", "*")).first))
    end

    it "refuses an invalid assessment and writes no record" do
      data.delete("flags")

      error = assert_raises(Assess::Assessment::Invalid) { store.record(project: "acme", assessment: assessment) }
      assert_match(/flags: the section is missing/, error.message)
      assert_equal([], rows)
    end

    it "refuses a ticket key that would name a folder outside the store" do
      data["ticket"]["key"] = "../DS-0000"

      error = assert_raises(Assess::Assessment::Invalid) { store.record(project: "acme", assessment: assessment) }
      assert_match(/key "\.\.\/DS-0000" must be letters, digits, dots, dashes or underscores/, error.message)
      refute(File.exist?(File.join(dir, "DS-0000")), "a folder was written outside the store")
    end

    it "records a file that cannot be assessed with no estimate" do
      short = data.slice("ticket", "data_as_of", "summary", "plain_words", "questions_for_others")
                  .merge("top_line" => "cannot_assess")
      store.record(project: "acme", assessment: assessment(short))

      assert_equal({ "top_line" => "cannot_assess", "kind" => nil, "estimate" => nil },
                   rows.first.slice("top_line", "kind", "estimate"))
    end

    it "gives two recordings in the same second their own folders" do
      first = store.record(project: "acme", assessment: assessment, recorded_at: "2026-12-13T10:00:00Z")
      second = store.record(project: "acme", assessment: assessment, recorded_at: "2026-12-13T10:00:00Z")

      assert_equal(["DS-0000/records/2026-12-13T100000Z", "DS-0000/records/2026-12-13T100000Z-2"], [first, second])
      assert_equal(2, rows.size)
    end
  end

  describe "#for_ticket" do
    it "gives two records for a ticket recorded twice, newest first" do
      store.record(project: "acme", assessment: assessment, recorded_at: "2026-12-13T10:00:00Z")
      data["estimate"]["points"] = 8
      store.record(project: "acme", assessment: assessment, recorded_at: "2026-12-14T10:00:00Z")

      assert_equal([{ "recorded_at" => "2026-12-14T10:00:00Z", "estimate" => 8 },
                    { "recorded_at" => "2026-12-13T10:00:00Z", "estimate" => 5 }],
                   store.for_ticket("acme", "DS-0000").map { |row| row.slice("recorded_at", "estimate") })
    end

    it "leaves out the records of another project" do
      store.record(project: "other", assessment: assessment)

      assert_equal([], store.for_ticket("acme", "DS-0000"))
    end

    it "leaves out the data" do
      store.record(project: "acme", assessment: assessment)

      refute(store.for_ticket("acme", "DS-0000").first.key?("data"))
    end
  end

  describe "#find" do
    it "returns the record that the id names" do
      id = store.record(project: "acme", assessment: assessment, decision: "Build less.")

      assert_equal({ "ticket" => "DS-0000", "decision" => "Build less." }, store.find(id).slice("ticket", "decision"))
    end

    it "returns nil when no record has that id" do
      assert_nil(store.find(7))
      assert_nil(store.find("DS-0000/records/2026-12-13T100000Z"))
    end

    it "returns nil for an id that leaves the store" do
      assert_nil(store.find("../../etc/records/passwd"))
    end
  end

  describe "beside the working files" do
    it "leaves the ticket's working folder as it is" do
      working = File.join(scratch, "DS-0000")
      FileUtils.mkdir_p(working)
      File.write(File.join(working, "assessment.json"), "working copy")
      store.record(project: "acme", assessment: assessment)

      assert_equal("working copy", File.read(File.join(working, "assessment.json")))
      assert_equal(["assessment.json", "records"], Dir.children(working).sort)
    end
  end

  describe "the store path" do
    it "is the home folder when the variable is not set" do
      assert_equal(Assess::Home.dir({}), Assess::AssessmentStore.path({}))
    end

    it "follows the home folder that ASSESS_HOME names" do
      assert_equal(dir, Assess::AssessmentStore.path("ASSESS_HOME" => dir))
    end

    it "is the folder the ASSESS_STORE variable names" do
      assert_equal(scratch, Assess::AssessmentStore.path("ASSESS_STORE" => scratch))
    end
  end

  describe "bin/assess_record" do
    def run_record(*args, json: fixture)
      Open3.capture3({ "ASSESS_STORE" => scratch }, "ruby", File.join(toolkit, "bin", "assess_record"), "--project", "acme", *args, json)
    end

    it "writes to the folder ASSESS_STORE names and prints the record id" do
      out, _err, status = run_record("--decision", "Build less.")

      assert_equal(0, status.exitstatus)
      assert_match(%r{\Arecorded DS-0000/records/\d{4}-\d\d-\d\dT\d{6}Z  DS-0000  not_ready\n\z}, out)
      assert_equal([{ "project" => "acme", "ticket" => "DS-0000", "decision" => "Build less." }],
                   rows.map { |row| row.slice("project", "ticket", "decision") })
    end

    it "refuses an invalid file, names the section and writes no record" do
      bad = File.join(dir, "assessment.json")
      File.write(bad, JSON.generate(data.except("findings")))
      _out, err, status = run_record(json: bad)

      assert_equal(1, status.exitstatus)
      assert_match(/findings: the section is missing/, err)
      assert_equal([], rows)
    end
  end
end
