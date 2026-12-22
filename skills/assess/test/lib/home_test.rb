# frozen_string_literal: true

require "fileutils"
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

  it "is the folder ASSESS_HOME names, when set" do
    assert_equal(File.join(scratch, "mine"), Assess::Home.dir({ "ASSESS_HOME" => File.join(scratch, "mine") }, from: repo))
  end

  it "uses the folder's name outside a git repo" do
    plain = File.join(scratch, "loose")
    FileUtils.mkdir_p(plain)

    assert_equal(File.join(parent, "loose"), Assess::Home.dir({}, from: plain))
  end

  it "never reads the shared settings.yml of older releases" do
    FileUtils.mkdir_p(parent)
    File.write(File.join(parent, "settings.yml"), "project: collections-prototype\n")

    assert_equal("default", Assess::Home.project({}, from: repo))
  end

  it "reads the project's own settings.yml" do
    FileUtils.mkdir_p(File.join(parent, "backroads"))
    File.write(File.join(parent, "backroads", "settings.yml"), "project: backroads\n")

    assert_equal("backroads", Assess::Home.project({}, from: repo))
  end
end
