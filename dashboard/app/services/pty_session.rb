require "pty"
require "io/console"

# A program in a terminal, with its latest output and the pages that show it. It goes on
# without any page, until it ends by itself or a person ends it.
#
# Pages get their messages straight from here. Action Cable's broadcasts go through a pool of
# threads and don't keep the order: the end of a program can overtake its last output.
class PtySession
  KEEP     = 1_000_000 # bytes of output for a page that comes back
  INTERVAL = 0.020     # seconds between two messages, or the browser can't keep up
  AT_ONCE  = 131_072   # bytes in one message. With more to say, the program has to wait.

  # The beginning of a character whose other bytes haven't arrived yet
  UNFINISHED = /(?:[\xC2-\xDF]|[\xE0-\xEF][\x80-\xBF]?|[\xF0-\xF4][\x80-\xBF]{0,2})\z/n
  # What programs switch on or off, mostly once: the mouse, or "mark text that was pasted"
  SWITCH = /\e\[\?([\d;]+)([hl])/

  # A page is anything with a `call` that takes a message and returns false when it's gone.
  # The program starts in a thread, because TerminalChannel must not wait: after the start of
  # the server it takes seconds until the environment for programs is known.
  def initialize(command, page:, cols:, rows:)
    @lock     = Mutex.new
    @pages    = [ page ]
    @output   = +""
    @switches = {}
    @ended    = false
    @input    = Queue.new
    @size     = [ 30, 120 ]
    resize(cols, rows)
    environment = ShellEnvironment # threads of our own must not load classes
    Thread.new { run(command, environment) }
  end

  def ended? = @ended

  # Sends the page the output so far, then everything that follows. Returns nil if the
  # program has ended.
  def attach(page)
    @lock.synchronize do
      next if @ended

      page.call({ replay: @switches.map { |number, state| "\e[?#{number}#{state}" }.join + @output })
      @pages << page
      self
    end
  end

  def detach(page)
    @lock.synchronize { @pages.delete(page) }
  end

  def write(input)
    @input << input
  rescue ClosedQueueError
    nil # the program ended a moment ago
  end

  def resize(cols, rows)
    return unless cols.positive? && rows.positive?

    @lock.synchronize do
      @size = [ rows, cols ]
      apply_size
    end
  end

  # Ctrl+C and Ctrl+D first, as a person would do it: inside a container the program would
  # go on if only its `docker exec` ended. With a pause, because Ctrl+C throws away what was
  # typed after it, and three times, for programs in programs. Then HUP, as when a terminal
  # window closes (shells ignore TERM), and KILL if that doesn't help either.
  def stop
    finish
    return unless @pid # it hadn't started yet, and now it won't

    Thread.new do # this can take seconds
      [ "\x03", "\x04" ].cycle(3) do |key|
        @writer.write_nonblock(key) rescue nil
        break if @reaper.join(0.3)
      end
      close
      %w[HUP KILL].each do |signal|
        Process.kill(signal, @pid) if @reaper.alive?
        @reaper.join(3)
      rescue Errno::ESRCH
        nil
      end
    end
  end

  private

  def run(command, environment)
    return unless start(command, environment)

    Thread.new { pass_on_input }
    pass_on_output
  end

  # Returns nil if there's no program: it couldn't start, or the person ended it before.
  def start(command, environment)
    variables = environment.for_programs
    @lock.synchronize do
      next if @ended

      @reader, @writer, @pid = PTY.spawn(variables, command)
      @reaper = Process.detach(@pid) # cleans up after the program
      apply_size
      true
    end
  rescue => e
    finish "The terminal didn't start: #{e.message}"
    nil
  end

  def apply_size
    @reader&.winsize = @size
  rescue Errno::EIO, IOError
    nil # the program ended a moment ago
  end

  # Writing waits when the program doesn't read, so it has a thread and a queue.
  def pass_on_input
    while (input = @input.pop)
      @writer.write(input)
    end
  rescue Errno::EIO, IOError
    nil # the program has ended
  end

  def pass_on_output
    bytes, sent_at = "".b, 0
    loop do
      wait_for_output
      bytes << read
      while (pause = sent_at + INTERVAL - now).positive?
        if bytes.bytesize >= AT_ONCE
          sleep pause
        elsif @reader.wait_readable(pause)
          bytes << read
        end
      end
      unfinished = bytes.last(3)[UNFINISHED].to_s.bytesize
      show bytes.slice!(0, bytes.bytesize - unfinished)
      sent_at = now
    end
  rescue EOFError, Errno::EIO, IOError
    show bytes
  rescue => e
    finish e.message
  ensure
    finish
    close
  end

  def wait_for_output
    until @reader.wait_readable(1)
      # A job in the background can hold on to the terminal after its shell has ended.
      raise EOFError unless @reaper.alive?
    end
  end

  def read
    @reader.read_nonblock(32_768)
  rescue IO::WaitReadable
    "" # nothing there after all
  end

  def show(bytes)
    text = bytes.force_encoding(Encoding::UTF_8).scrub
    return if text.empty?

    @lock.synchronize do
      remember text
      tell_pages({ output: text })
    end
  end

  def remember(text)
    @output << text
    excess = @output.bytesize - KEEP
    return if excess < KEEP / 10 # cutting copies everything, so not each time

    # Cut where a line or a control sequence begins, or at least a character.
    rest = @output.b.byteslice(excess..)
    cut  = excess + (rest.first(1_000).index(/\e|(?<=\n)/n) || rest.index(/[^\x80-\xBF]/n))
    @output.byteslice(0, cut).scan(SWITCH) do |numbers, state|
      numbers.split(";").each { |number| @switches[number] = state }
    end
    @output = @output.byteslice(cut..)
  end

  def finish(error = nil)
    @lock.synchronize do
      next if @ended

      @ended = true
      @input.close
      tell_pages({ error: error, exited: true }.compact)
      @pages.clear
    end
  end

  def tell_pages(message)
    @pages.select! do |page|
      page.call(message) != false
    rescue => e
      Rails.logger.warn "A page of a terminal is gone: #{e.class}: #{e.message}"
      false
    end
  end

  def close
    [ @reader, @writer ].each { |io| io.close rescue nil }
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end
