# frozen_string_literal: true

require "open3"
require "yaml"

# Where the skill lives, and where one person keeps the assessments of one project.
#
# The skill folder holds code and the template, and nothing a person edits. The home folder holds
# what belongs to that person on that project: settings.yml, one folder for each ticket, and the
# records below each one. Each project gets its own home, so one project's settings never steer an
# assessment of another. The home is, in order:
#   1. the folder ASSESS_HOME names (the specs set it, so that they never open the real one);
#   2. ~/assessments/<project>/, where <project> is the name of the repo's folder (the main checkout's
#      name, also from a worktree).
module Assess
  ROOT = File.expand_path("..", __dir__)

  module Home
    PARENT = "~/assessments"
    VARIABLE = "ASSESS_HOME"
    SETTINGS = "settings.yml"

    module_function

    def dir(env = ENV, from: Dir.pwd)
      chosen = env[VARIABLE].to_s.strip
      return File.expand_path(chosen) unless chosen.empty?

      File.join(File.expand_path(PARENT), project_name(from))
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

    # A worktree's folder is named for its branch. The common git dir sits in the main checkout.
    def project_name(from)
      out, status = Open3.capture2("git", "-C", from, "rev-parse", "--path-format=absolute", "--git-common-dir", err: File::NULL)
      common = out.strip
      return File.basename(File.dirname(common)) if status.success? && File.basename(common) == ".git"

      File.basename(File.expand_path(from))
    end
  end
end
