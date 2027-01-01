# frozen_string_literal: true

# tmux starts this supervisor as the foreground process-group leader. Only the
# original socket peer can release the one-shot argv or keep the program alive.
require "socket"

directory, title = ARGV
if title == "prepare"
  begin
    UNIXSocket.open(File.join(directory, "prepare.sock")) do |socket|
      socket.puts(Process.pid)
      socket.read(1)
    end
  rescue Errno::ENOENT, Errno::ECONNREFUSED, Errno::ECONNRESET
    # The launching owner has already unwound.
  end
  exit
end
exit 1 unless Process.getpgrp == Process.pid
# The process of a plain pane does not stay stopped: tmux continues its group, or
# the kernel discards the stop. The application is this process's child.
def resume(child)
  Process.kill("CONT", -Process.getpgid(child))
rescue Errno::EPERM
  # It changed to a user this process cannot signal.
end
# In a plain pane the application leads the terminal's foreground group and cannot
# leave it. Here it can, as timeout(1) does, and could then not read. Ruby has no
# tcgetpgrp and tcsetpgrp, which are these two requests.
GET_FOREGROUND, SET_FOREGROUND = RUBY_PLATFORM.include?("linux") ? [0x540f, 0x5410] : [0x40047477, 0x80047476]
def follow(child)
  group = Process.getpgid(child)
  return if group == Process.pid

  foreground = [0].pack("i")
  $stdin.ioctl(GET_FOREGROUND, foreground)
  # A shell with job control has moved the foreground itself.
  return unless foreground.unpack1("i") == Process.pid

  $stdin.ioctl(SET_FOREGROUND, [group].pack("i"))
  Process.kill("CONT", -group) # A read in the background can have stopped it.
rescue SystemCallError
  # It has a session of its own, or the terminal is gone.
end
begin
  owner = UNIXSocket.new(File.join(directory, "owner.sock"))
rescue Errno::ENOENT, Errno::ECONNREFUSED
  exit 1
end
owner.close_on_exec = true
# The terminal and the worker can signal the whole process group. The worker's
# exec restores the default of each signal caught here. Some are ignored already:
# tmux does so with TTOU, which lets a background process write. CHLD does no harm.
((1..64).to_a - [Signal.list.fetch("CHLD")]).each do |signal|
  inherited = Signal.trap(signal) {}
  Signal.trap(signal, "IGNORE") if inherited == "IGNORE"
rescue ArgumentError, SystemCallError
  # KILL, STOP, and what Ruby or the system reserves.
end
begin
  owner.puts(Process.pid)
  exit unless owner.read(1) == "G"
  argv, environment = %w[argv environment].map do |name|
    path = File.join(directory, name)
    File.binread(path).split("\0".b, -1).tap { File.unlink(path) }
  end
  Dir.rmdir(directory)
  owner.write("A")
  begin
    child = Process.spawn(environment.each_slice(2).to_h, [argv.first, argv.first], *argv.drop(1), close_others: true)
  rescue SystemCallError => error
    owner.puts("spawn #{error.errno}")
  else
    loop do
      _, status = Process.waitpid2(child, Process::WNOHANG | Process::WUNTRACED)
      if status&.stopped?
        resume(child)
      elsif status
        child = nil
        owner.puts(status.signaled? ? "signal #{status.termsig}" : "exit #{status.exitstatus}")
        # This write blocks while the terminal's output is suspended.
        Thread.new do
          # CAN ends an unfinished escape, except a DCS, which needs ST. tmux
          # parses the uppercase title after preceding output, and the title
          # survives PTY uppercase conversion.
          $stdout.syswrite("\x18\e\\\e]2;#{title}\a")
        rescue SystemCallError
          Process.kill("KILL", 0) # The terminal is gone.
        end
        break
      end
      follow(child)
      exit if IO.select([owner], nil, nil, 0.01)
    end
  end
  owner.read(1) # Keep the process generation live until close or owner death.
rescue Errno::EPIPE, Errno::ECONNRESET
  # The owner disappeared.
ensure
  owner.close
  begin
    # The unreaped child pins its PID, also after it leaves this process group.
    Process.kill("KILL", child) if child
  rescue Errno::EPERM
    # It changed to a user this process cannot signal.
  end
  Process.kill("KILL", 0) # Our live process still pins this process group.
end
