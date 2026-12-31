# frozen_string_literal: true

require "minitest/autorun"
require "socket"
require "tmpdir"
require "fileutils"
require "tremula"

module TremulaTestHelpers
  DEFAULT_TREMULA_BIN = "/Users/stephenbelanger/Code/crystal/tremula/tremula/bin/tremula"

  def tremula_bin
    ENV.fetch("TREMULA_BIN", DEFAULT_TREMULA_BIN)
  end

  def require_tremula_bin!
    bin = tremula_bin
    skip "Tremula binary not available at #{bin}" unless File.executable?(bin)
    bin
  end

  def free_port
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    server.close
    port
  end

  def spawn_tremula(port:, args: [])
    bin = require_tremula_bin!
    cmd = [bin, "--host=127.0.0.1", "--port=#{port}", *args]
    pid = Process.spawn(*cmd, out: File::NULL, err: File::NULL)
    wait_for_port("127.0.0.1", port, pid: pid)
    pid
  end

  def wait_for_port(host, port, pid:, timeout: 10.0)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      if Process.waitpid(pid, Process::WNOHANG)
        raise "Tremula process #{pid} exited prematurely while waiting for port #{port}"
      end

      begin
        sock = TCPSocket.new(host, port)
        sock.close
        return
      rescue Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ETIMEDOUT
        raise "Timed out waiting for Tremula on #{host}:#{port}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

        sleep 0.02
      end
    end
  end

  def stop_process(pid)
    return unless pid

    begin
      Process.kill("TERM", pid)
    rescue Errno::ESRCH
      return
    end

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3.0
    loop do
      return if Process.waitpid(pid, Process::WNOHANG)

      if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        Process.kill("KILL", pid) rescue nil
        Process.waitpid(pid) rescue nil
        return
      end
      sleep 0.02
    end
  rescue Errno::ECHILD, Errno::ESRCH
    nil
  end

  def wait_until(timeout: 15.0, interval: 0.05)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      result = yield
      return result if result

      raise "Timed out waiting for condition" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep interval
    end
  end
end
