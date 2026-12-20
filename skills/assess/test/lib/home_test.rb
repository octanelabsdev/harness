# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "tmpdir"
require "minitest/autorun"

require_relative "../../lib/home"

# Each project has its own home, so /assess in one repo never reads another project's settings.
# HOME points at a scratch folder, so the real ~/assessments is never opened.
describe(Assess::Home) do
  let(:scratch) { File.realpath(Dir.mktmpdir("assess-home-test")) }
  let(:repo) { File.join(scratch, "code", "backroads") }
  let(:parent) { File.join(scratch, "assessments") }

  before do
    @home = ENV["HOME"]
    ENV["HOME"] = scratch
    FileUtils.mkdir_p(repo)
    git("init", "-q")
  end

  after do
    ENV["HOME"] = @home
    FileUtils.remove_entry(scratch, true)
  end

  def git(*args) = Open3.capture2e("git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.com", *args)

  def harness_json(hash)
    FileUtils.mkdir_p(File.join(repo, ".claude"))
    File.write(File.join(repo, ".claude", "harness.json"), JSON.generate(hash))
  end

  it "is ~/assessments/<project> by default, named for the repo" do
    assert_equal(File.join(parent, "backroads"), Assess::Home.dir({}, from: repo))
  end

  it "keeps the main checkout's name inside a worktree" do
    git("commit", "-q", "--allow-empty", "-m", "base")
    tree = File.join(scratch, "code", "backroads-fix-feed")
    _out, status = git("worktree", "add", "-q", tree)
    assert(status.success?, "git worktree add failed")

    assert_equal(File.join(parent, "backroads"), Assess::Home.dir({}, from: tree))
  end

  it "takes assess.home from the project's harness.json, relative to the repo" do
    harness_json("assess" => { "home" => "notes/assessments" })

    assert_equal(File.join(repo, "notes", "assessments"), Assess::Home.dir({}, from: File.join(repo, ".claude")))
  end

  it "lets ASSESS_HOME win over harness.json" do
    harness_json("assess" => { "home" => "notes/assessments" })

    assert_equal(File.join(scratch, "mine"), Assess::Home.dir({ "ASSESS_HOME" => File.join(scratch, "mine") }, from: repo))
  end

  it "uses the folder's name outside a git repo" do
    plain = File.join(scratch, "loose")
    FileUtils.mkdir_p(plain)

    assert_equal(File.join(parent, "loose"), Assess::Home.dir({}, from: plain))
  end

  describe "the shared settings.yml of older releases" do
    before do
      FileUtils.mkdir_p(parent)
      File.write(File.join(parent, "settings.yml"), "project: collections-prototype\n")
    end

    it "is never read for another project" do
      assert_equal({}, Assess::Home.settings({}, from: repo))
      assert_equal("default", Assess::Home.project({}, from: repo))
    end

    it "is named, with its project, so the owner can move it" do
      note = Assess::Home.stray_settings({}, from: repo)

      assert_match(/is for project collections-prototype\. This project's home is #{Regexp.escape(File.join(parent, "backroads"))}/, note)
    end

    it "is not mentioned once the project has its own settings" do
      FileUtils.mkdir_p(File.join(parent, "backroads"))
      File.write(File.join(parent, "backroads", "settings.yml"), "project: backroads\n")

      assert_nil(Assess::Home.stray_settings({}, from: repo))
      assert_equal("backroads", Assess::Home.project({}, from: repo))
    end
  end
end
