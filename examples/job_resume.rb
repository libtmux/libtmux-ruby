# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "libtmux"
require "tmpdir"

class InventoryJob
  VERSION = 1
  STAGES = {
    "normalize" => "normalized.json",
    "summarize" => "summary.json"
  }.freeze

  def self.worker(stage, source, destination, option = nil)
    result =
      case stage
      when "normalize"
        File
          .readlines(source, encoding: "UTF-8", chomp: true)
          .map do |line|
            name, quantity = line.split("\t", 2)
            if name.to_s.strip.empty? || !quantity
              raise ArgumentError,
                    "Expected a name and count separated by a tab"
            end

            [name.strip.capitalize, Integer(quantity, 10)]
          end
      when "summarize"
        if option == "--fail"
          puts "injected failure in summarize (résumé)"
          return 23
        end
        totals = Hash.new(0)
        JSON
          .parse(File.read(source, encoding: "UTF-8"))
          .each { |name, quantity| totals[name] += quantity }
        totals.sort.to_h
      else
        raise ArgumentError, "Unknown inventory worker"
      end
    File.write(destination, JSON.generate(result) + "\n")
    0
  end

  def initialize(input, state, fail_summarize:)
    @input, @state, @fail_summarize =
      input,
      File.expand_path(state),
      fail_summarize
    @checkpoint = File.join(@state, "checkpoint.json")
  end

  def run
    FileUtils.mkdir_p(@state)
    File.open(File.join(@state, "job.lock"), "a") do |lock|
      unless lock.flock(File::LOCK_EX | File::LOCK_NB)
        raise "This state directory is in use"
      end

      Dir.mktmpdir("libtmux-ruby-job-", @state) do |scratch|
        source = File.join(scratch, "input.tsv")
        File.binwrite(source, File.binread(@input))
        input_hash = digest(source)
        source_hash = input_hash
        checkpoints = read_checkpoints
        STAGES.each do |stage, filename|
          output = File.join(@state, filename)
          key = { "input" => input_hash, "source" => source_hash }
          artifact_hash = File.file?(output) ? digest(output) : nil
          if artifact_hash &&
               checkpoints[stage] == key.merge("artifact" => artifact_hash)
            puts "#{stage} cached"
          else
            candidate = File.join(scratch, filename)
            status = run_stage(stage, source, candidate)
            return status unless status.zero?

            artifact_hash = digest(candidate)
            checkpoints[stage] = key.merge("artifact" => artifact_hash)
            File.rename(candidate, output)
            staged_checkpoint = File.join(scratch, "checkpoint.json")
            File.write(
              staged_checkpoint,
              JSON.generate({ "version" => VERSION, "stages" => checkpoints }) +
                "\n"
            )
            File.rename(staged_checkpoint, @checkpoint)
            puts "#{stage} completed"
          end
          source = output
          source_hash = artifact_hash
        end
        puts File.read(source)
      ensure
        @server&.close
      end
    end
    0
  end

  private

  def digest(path)
    Digest::SHA256.file(path).hexdigest
  end

  def read_checkpoints
    data = JSON.parse(File.read(@checkpoint, encoding: "UTF-8"))
    if data.is_a?(Hash) && data["version"] == VERSION &&
         data["stages"].is_a?(Hash)
      return data["stages"]
    end

    {}
  rescue Errno::ENOENT, JSON::ParserError
    {}
  end

  def run_stage(stage, source, destination)
    unless @server
      @server =
        LibTmux::Server.start(
          executable: ENV.fetch("LIBTMUX_TEST_TMUX", "tmux")
        )
      @server.options(scope: :window).set("remain-on-exit", "on")
      @session = @server.new_session(name: "inventory", command: ["/bin/cat"])
    end
    command = [
      Gem.ruby,
      File.expand_path(__FILE__),
      "--worker",
      stage,
      source,
      destination
    ]
    command << "--fail" if stage == "summarize" && @fail_summarize
    channel = "inventory-#{stage}-exited"
    @server.hooks.set("pane-died", command: "wait-for -S #{channel}")
    receipt = @session.new_window(name: stage, command: command, receipt: true)
    @server.wait_for(channel, timeout: 5)
    pane = receipt.pane
    snapshot = pane.snapshot
    raise "#{stage} exit was not recorded by tmux" unless snapshot.dead?

    status = snapshot.dead_status
    return 0 if status == 0

    warn(
      (
        if status
          "#{stage} exited with status #{status}"
        else
          "#{stage} ended without an exit status"
        end
      )
    )
    warn pane.capture(start: -32, join: true).text(invalid: :replace).rstrip
    status || 1
  rescue LibTmux::DeadlineExceeded
    warn "#{stage} exceeded its deadline"
    1
  end
end

begin
  exit InventoryJob.worker(*ARGV.drop(1)) if ARGV.first == "--worker"
  options = ARGV.drop(2)
  if ARGV.length < 2 || ![[], ["--fail-summarize"]].include?(options)
    abort "usage: ruby job_resume.rb INPUT STATE_DIRECTORY [--fail-summarize]"
  end

  exit InventoryJob.new(*ARGV.take(2), fail_summarize: !options.empty?).run
rescue => error
  abort error.message
end
