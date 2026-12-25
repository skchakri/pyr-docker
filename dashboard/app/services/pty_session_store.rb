class PtySessionStore
  BUFFER_SIZE = 100_000 # bytes of scrollback to replay on reattach

  @sessions = {}
  @mutex    = Mutex.new

  class << self
    def get(key)
      @mutex.synchronize { @sessions[key] }
    end

    # reaper: the Process.detach thread. It ends with the program and cleans up after it.
    def create(key, reader:, writer:, pid:, read_thread:, reaper:)
      # Writing waits when the program doesn't read, so it gets a thread and a queue.
      input = Queue.new
      Thread.new do
        while (data = input.pop)
          writer.write(data)
        end
      rescue Errno::EIO, IOError
        nil # the program has ended
      end

      @mutex.synchronize do
        @sessions[key] = {
          reader:      reader,
          writer:      writer,
          pid:         pid,
          read_thread: read_thread,
          reaper:      reaper,
          input:       input,
          buffer:      +"",
          created_at:  Time.now
        }
      end
    end

    def delete(key)
      @mutex.synchronize { @sessions.delete(key) }&.tap { |session| session[:input].close }
    end

    def exists?(key)
      @mutex.synchronize { @sessions.key?(key) }
    end

    def append_buffer(key, data)
      @mutex.synchronize do
        s = @sessions[key]
        return unless s
        s[:buffer] << data
        excess = s[:buffer].bytesize - BUFFER_SIZE
        s[:buffer] = s[:buffer].byteslice(excess, s[:buffer].bytesize) if excess > 0
      end
    end

    def buffer(key)
      @mutex.synchronize { @sessions.dig(key, :buffer)&.dup || "" }
    end

    def write(key, data)
      @mutex.synchronize { @sessions.dig(key, :input) }&.push(data)
    rescue ClosedQueueError
      nil # ended a moment ago
    end

    def resize(key, cols, rows)
      session = @mutex.synchronize { @sessions[key] }
      return unless session
      return if cols.to_i <= 0 || rows.to_i <= 0

      # Try the master read side first (most reliable for PTY.spawn), then writer.
      [ session[:reader], session[:writer] ].compact.each do |io|
        io.winsize = [ rows.to_i, cols.to_i ]
        return
      rescue Errno::EIO, IOError, ArgumentError, NoMethodError, NotImplementedError
        next
      end
      nil
    end

    # { "avon" => ["console", "logs"] }: which terminals are running, with or without an open tab.
    def types_by_client
      keys = @mutex.synchronize { @sessions.keys }
      keys.map { |key| key.split("__", 2) }.group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
    end

    def cleanup_dead
      @mutex.synchronize do
        @sessions.each do |key, s|
          begin
            Process.kill(0, s[:pid])
          rescue Errno::ESRCH, Errno::EPERM
            @sessions.delete(key)
          end
        end
      end
    end
  end
end
