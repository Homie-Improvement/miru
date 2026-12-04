# frozen_string_literal: true

require "active_support/core_ext/enumerable"
require "fileutils"
require "open3"
require "tmpdir"

# Builds a temporary app tree that boots Rails with the tree itself as
# Rails.root, so a dotenv file written there is read only by children started
# in the tree, never by other test processes sharing the real checkout.
#
# A tree with its own git repository is the one the demo launcher boots, and
# the launcher builds both application images from it. An image build copies
# only real files inside the tree, so that tree is a full copy of the
# checkout's files rather than links to them.
module TimekeepingDotenvTree
  class GitError < StandardError; end

  # Ruby resolves symlinks when it requires a file, and these files find the
  # app root from their own location, so they are real copies in a linked
  # tree. The bin scripts are the ones `bin/timekeeping-demo up` runs for the
  # monolith: the launcher itself, its queue workers, and `bin/rails
  # db:prepare`; a symlinked copy would boot the checkout and read its .env
  # files instead of the tree's.
  COPIED_FILES = %w[
    config/application.rb config/environment.rb spec/rails_helper.rb
    bin/timekeeping-demo bin/timekeeping-demo-queue bin/rails
  ].freeze
  COPIED_DIRS = COPIED_FILES.map { |path| File.dirname(path) }.uniq.freeze
  # Top-level files that also load the app relative to themselves: rake reads
  # the Rakefile and puma reads config.ru.
  COPIED_TOP_LEVEL_FILES = %w[Rakefile config.ru].freeze
  # Fresh directories, so the children's caches and logs stay out of the checkout.
  OWN_DIRS = %w[tmp log].freeze
  # Puma writes its pid file here and does not create the directory, so the
  # monolith web server started in a tree would exit without it.
  PID_DIR = File.join("tmp", "pids")
  GIT_IDENTITY = %w[-c user.name=timekeeping-dotenv-tree -c user.email=timekeeping-dotenv-tree@localhost
                    -c commit.gpgsign=false].freeze

  module_function

  # own_git: gives the tree a repository of its own, committed once, and
  # fills it with copies of every file the checkout's git does not ignore,
  # so the tree holds no link out of itself. The launcher's version capture
  # runs git in its root, and its image builds use the root as their build
  # context. Without own_git the tree links to the checkout, .git included.
  # dotenv_file: names the file the dotenv content is written to, so a case
  # can prove that a plain .env, read in every environment, is handled too.
  def build(tree, dotenv:, dotenv_file: ".env.test.local", root: Rails.root, own_git: false)
    own_git ? copy_checkout(tree, root) : link_checkout(tree, root)
    OWN_DIRS.each { |dir| FileUtils.mkdir_p(File.join(tree, dir)) }
    FileUtils.mkdir_p(File.join(tree, PID_DIR))
    File.write(File.join(tree, dotenv_file), dotenv)
    commit_own_repository(tree) if own_git
  end

  def link_checkout(tree, root)
    skipped = OWN_DIRS + COPIED_DIRS + COPIED_TOP_LEVEL_FILES
    root.children.each do |entry|
      name = entry.basename.to_s
      next if dotenv_file?(name) || skipped.include?(name)

      File.symlink(entry.to_s, File.join(tree, name))
    end
    COPIED_DIRS.each { |dir| build_copied_dir(root.join(dir), File.join(tree, dir)) }
    COPIED_TOP_LEVEL_FILES.each { |name| FileUtils.cp(root.join(name).to_s, File.join(tree, name), preserve: true) }
  end

  def build_copied_dir(source, target)
    Dir.mkdir(target)
    source.children.each do |entry|
      path = File.join(target, entry.basename.to_s)
      if COPIED_FILES.include?(entry.relative_path_from(source.parent).to_s)
        FileUtils.cp(entry.to_s, path, preserve: true)
      else
        File.symlink(entry.to_s, path)
      end
    end
  end

  # Tracked files and new files git does not ignore, as they stand in the
  # working tree, so uncommitted changes reach the images too. A tracked file
  # deleted from the working tree is left out, and so is every dotenv file:
  # the only one in the tree is the one this module writes. A symlink the
  # checkout tracks is copied as the same link.
  def copy_checkout(tree, root)
    git(root.to_s, "ls-files", "-z", "--cached", "--others", "--exclude-standard").split("\0").uniq.each do |path|
      source = root.join(path)
      next if dotenv_file?(File.basename(path)) || !(source.symlink? || source.file?)

      target = File.join(tree, path)
      FileUtils.mkdir_p(File.dirname(target))
      if source.symlink?
        File.symlink(File.readlink(source), target)
      else
        FileUtils.cp(source.to_s, target, preserve: true)
      end
    end
  end

  def dotenv_file?(name)
    name.start_with?(".env")
  end

  # The copied .gitignore keeps what the apps write under tmp and log out of
  # the commit and out of the version capture's changes.
  def commit_own_repository(tree)
    git(tree, "init", "--quiet")
    git(tree, "add", "--all")
    git(tree, *GIT_IDENTITY, "commit", "--quiet", "--no-verify", "--message", "Temporary dotenv tree")
  end

  # Inherited GIT_* variables (GIT_DIR, GIT_WORK_TREE, GIT_INDEX_FILE and the
  # like) override the working directory's repository, so a caller that set
  # them would have these writes land in its own repository. They are unset
  # for every git command run here.
  def git(dir, *args)
    unset_git_variables = ENV.keys.grep(/\AGIT_/).index_with(nil)
    output, status = Open3.capture2e(unset_git_variables, "git", *args, chdir: dir)
    raise GitError, "git failed in #{dir}: #{output}" unless status.success?

    output
  end
end
