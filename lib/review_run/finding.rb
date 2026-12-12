require 'date'
require 'time'
require 'yaml'

module ReviewRun
  class Finding
    class Error < StandardError; end

    KEYS = %w[id kind title severity post state list posted_in dismissed_by
              found_by first_seen location origin repro verified history].freeze
    KINDS = %w[code design].freeze
    SEVERITIES = %w[BUG LIKELY_BUG SUSPICIOUS RISKY NITPICK TYPO].freeze
    POSTS = %w[POST POST-MINOR FYI].freeze
    STATES = %w[open fixed withdrawn closed regressed dismissed].freeze
    LISTS = %w[new known under_discussion posted fixed].freeze
    ORIGINS = %w[new pre-existing].freeze
    VERIFIED = %w[repro reading].freeze
    CARRIED = %w[open regressed fixed dismissed].freeze

    ENUMS = {
      'kind' => KINDS, 'severity' => SEVERITIES, 'post' => POSTS,
      'state' => STATES, 'list' => LISTS, 'origin' => ORIGINS,
      'verified' => VERIFIED
    }.freeze

    FRONT_MATTER = /\A---[ \t]*\n(.*?)^---[ \t]*(?:\n|\z)(.*)\z/m

    attr_reader :header, :body

    def self.parse(path)
      text = File.read(path, encoding: 'UTF-8').scrub.gsub("\r\n", "\n")
      m = FRONT_MATTER.match(text) or raise Error, "#{path}: missing front matter"
      begin
        header = stringify_times(YAML.safe_load(m[1], permitted_classes: [Date, Time]))
      rescue Psych::Exception => e
        raise Error, "#{path}: bad YAML: #{e.message}"
      end
      raise Error, "#{path}: front matter is not a mapping" unless header.is_a?(Hash)

      header = header.transform_keys(&:to_s)
      validate!(header, path)
      new(header, m[2])
    end

    def self.stringify_times(v)
      case v
      when Hash then v.to_h { |k, x| [k, stringify_times(x)] }
      when Array then v.map { |x| stringify_times(x) }
      when Date then v.iso8601
      when Time then v.iso8601
      else v
      end
    end

    def self.validate!(header, path)
      %w[id title].each do |k|
        raise Error, "#{path}: missing #{k}" if header[k].nil? || header[k].to_s.empty?
      end
      id = header['id']
      raise Error, "#{path}: invalid id: #{id.inspect}" unless id.is_a?(String) && id.match?(/\AF\d+\z/)

      fs = header['first_seen']
      raise Error, "#{path}: invalid first_seen: #{fs.inspect}" unless fs.nil? || fs.is_a?(Integer)

      h = header['history']
      unless h.nil? || (h.is_a?(Array) && h.all?(Hash))
        raise Error, "#{path}: history must be a list of mappings"
      end
      ENUMS.each do |k, allowed|
        v = header[k]
        next if v.nil?

        raise Error, "#{path}: invalid #{k}: #{v.inspect}" unless allowed.include?(v)
      end
    end

    def self.format_id(n)
      format('F%03d', n)
    end

    def self.next_id(topic_dir)
      paths = Dir.glob(File.join(topic_dir, 'v*', 'findings', 'F*.md')) +
              Dir.glob(File.join(topic_dir, 'v*', 'tests', 'F*.sh'))
      max = paths.filter_map { |p| File.basename(p)[/\AF(\d+)\.(?:md|sh)\z/, 1]&.to_i }.max
      format_id((max || 0) + 1)
    end

    def initialize(header, body)
      @header = header
      @body = body
    end

    def id
      @header['id']
    end

    def append_history(v:, **fields)
      entry = { 'v' => v }.merge(fields.transform_keys(&:to_s))
      list = (@header['history'] ||= [])
      list.reject! { |h| h['v'] == v }
      list << entry
      self
    end

    def write(path)
      ordered = KEYS.select { |k| @header.key?(k) }.to_h { |k| [k, @header[k]] }
      @header.each { |k, v| ordered[k] = v unless ordered.key?(k) }
      File.write(path, "#{YAML.dump(ordered)}---\n#{@body}")
    end
  end
end
