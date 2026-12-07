require 'fileutils'
require 'set'

module ReviewRun
  # Queue file plus its processed file. Processed file:
  #   <offset>          lines before it are done
  #   done <i> ...      done lines at or past offset (finished out of order)
  #   current <i>|-     line under review, '-' when idle
  # A bare offset (no current line) is the old format: the line at offset is in flight.
  class QueueState
    attr_reader :offset, :done, :current

    def initialize(queue_file, processed_file)
      @queue_file = queue_file
      @processed_file = processed_file
      load
    end

    def lines
      return [] unless File.exist?(@queue_file)

      File.readlines(@queue_file, chomp: true).reject(&:empty?)
    end

    # [[index, line], ...] not done yet, in queue order
    def pending(all = lines)
      (@offset...all.size).reject { |i| @done.include?(i) }.map { |i| [i, all[i]] }
    end

    def in_flight
      @legacy ? @offset : @current
    end

    def start(idx)
      @current = idx
      @legacy = false
      save
    end

    def finish(idx)
      @done << idx
      @offset += 1 while @done.delete?(@offset)
      @done.reject! { |i| i < @offset }
      @current = nil if @current == idx
      @legacy = false
      save
    end

    private

    def load
      @offset = 0
      @done = Set.new
      @current = nil
      @legacy = true
      return unless File.exist?(@processed_file)

      rows = File.readlines(@processed_file, chomp: true).map(&:split).reject(&:empty?)
      @offset = rows.first&.first.to_i
      rows.drop(1).each do |key, *vals|
        case key
        when 'done' then @done.merge(vals.map(&:to_i))
        when 'current'
          @legacy = false
          @current = vals.first.to_s.match?(/\A\d+\z/) ? vals.first.to_i : nil
        end
      end
      @done.reject! { |i| i < @offset }
    end

    def save
      out = +"#{@offset}\n"
      out << "done #{@done.sort.join(' ')}\n" unless @done.empty?
      out << "current #{@current || '-'}\n"
      tmp = "#{@processed_file}.#{Process.pid}.tmp"
      File.write(tmp, out)
      File.rename(tmp, @processed_file)
    end
  end
end
