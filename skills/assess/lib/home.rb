# frozen_string_literal: true

require "json"
require "open3"
require "yaml"

# Where the skill lives, and where one person keeps the assessments of one project.
#
# The skill folder holds code and the template, and nothing a person edits. The home folder holds
# what belongs to that person on that project: settings.yml, one folder for each ticket, and the
# records below each one. Each project gets its own home, so one project's settings never steer an
# assessment of another. The home is, in order:
#   1. the folder ASSESS_HOME names (the specs set it, so that they never open the real one);
#   2. assess.home in the project's .claude/harness.json;
#   3. ~/assessments/<project>/, where <project> is the name of the repo's folder (the main checkout's
#      name, also from a worktree).
module Assess
  ROOT = File.expand_path("..", __dir__)

  module Home
    PARENT = "~/assessments"
    VARIABLE = "ASSESS_HOME"
    SETTINGS = "settings.yml"
    CONFIG = File.join(".claude", "harness.json")

    module_function

    def dir(env = ENV, from: Dir.pwd)
      chosen = env[VARIABLE].to_s.strip
      return File.expand_path(chosen) unless chosen.empty?

      top = toplevel(from)
      configured = configured_home(top)
      return File.expand_path(configured, top) if configured

      File.join(File.expand_path(PARENT), project_name(from, top))
    end

    # An empty hash when the file is not there yet: the scripts need only the project name from it.
    def settings(env = ENV, from: Dir.pwd)
      path = File.join(dir(env, from: from), SETTINGS)
      File.file?(path) ? (YAML.safe_load_file(path) || {}) : {}
    end

    def project(env = ENV, from: Dir.pwd)
      name = settings(env, from: from)["project"].to_s.strip
      name.empty? ? "default" : name
    end

    # Older releases shared ~/assessments/settings.yml between projects. Its settings are for one
    # project only, so they are never read for another; this names the file, so the owner can move it.
    def stray_settings(env = ENV, from: Dir.pwd)
      home = dir(env, from: from)
      old = File.join(File.expand_path(PARENT), SETTINGS)
      return nil if File.file?(File.join(home, SETTINGS)) || !File.file?(old)

      owner = (YAML.safe_load_file(old) || {})["project"].to_s.strip
      "#{old} is from an older release#{" and is for project #{owner}" unless owner.empty?}. " \
        "This project's home is #{home}. If those settings are for this project, move the file there."
    rescue Psych::Exception
      nil
    end

    def toplevel(from)
      out, status = Open3.capture2("git", "-C", from, "rev-parse", "--show-toplevel", err: File::NULL)
      status.success? ? out.strip : File.expand_path(from)
    end

    def configured_home(top)
      path = File.join(top, CONFIG)
      return nil unless File.file?(path)

      home = JSON.parse(File.read(path)).dig("assess", "home")
      home.is_a?(String) && !home.strip.empty? ? home.strip : nil
    rescue JSON::ParserError
      nil
    end

    # A worktree's folder is named for its branch. The common git dir sits in the main checkout.
    def project_name(from, top)
      out, status = Open3.capture2("git", "-C", from, "rev-parse", "--path-format=absolute", "--git-common-dir", err: File::NULL)
      common = out.strip
      return File.basename(File.dirname(common)) if status.success? && File.basename(common) == ".git"

      File.basename(top)
    end
  end
end
