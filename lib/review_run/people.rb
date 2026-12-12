require 'time'

module ReviewRun
  module People
    HACKORUM = 'git@hackorum.dev'.freeze
    ENCODED_WORD = /=\?([^?\s]+)\?([BbQq])\?([^?]*)\?=/
    TRAILER = /\A(Author|Co-authored-by):[ \t]*(.+)/i
    BOTS = %w[codecov codecov-commenter].freeze

    module_function

    def decode_header(str)
      s = str.gsub(/\r?\n[ \t]+/, ' ')
      s = s.gsub(/(#{ENCODED_WORD})\s+(?=#{ENCODED_WORD})/o) { Regexp.last_match(1) }
      s.gsub(ENCODED_WORD) do
        charset = Regexp.last_match(1)
        data = Regexp.last_match(3)
        raw = Regexp.last_match(2).casecmp?('B') ? data.unpack1('m') : data.tr('_', ' ').unpack1('M')
        raw.force_encoding(charset).encode('UTF-8', invalid: :replace, undef: :replace)
      rescue ArgumentError, EncodingError
        Regexp.last_match(0)
      end
    end

    def parse_address(str)
      s = str.to_s.strip
      return nil if s.empty?

      if (m = s.match(/\A(.*?)<([^>]*)>\s*\z/))
        name = unquote(m[1])
        email = m[2].strip
      elsif (m = s.match(/\A(.*?)(\S+@\S+)(.*)\z/m))
        name = unquote("#{m[1]} #{m[3]}".gsub(/\s+/, ' '))
        email = m[2].gsub(/\A[<>,;"']+|[<>,;"']+\z/, '')
        name = name.delete('<').strip
      else
        name = unquote(s)
        email = ''
      end
      name = email.split('@').first.to_s if name.empty? || name.include?('@')
      return nil if name.empty?

      email.empty? ? { 'name' => name } : { 'name' => name, 'email' => email }
    end

    def unquote(str)
      str.strip.sub(/\A"(.*)"\z/m, '\1').gsub(/\\(.)/, '\1').strip
    end

    def normalize(person)
      return nil unless person

      email = person['email'].to_s.strip
      name = person['name'].to_s.strip
      name = email.split('@').first.to_s if name.empty? || name.include?('@')
      return nil if name.empty?

      email.empty? ? { 'name' => name } : { 'name' => name, 'email' => email }
    end

    def noreply?(person) = person['email'].to_s.match?(/\Anoreply@/i)

    def dedup(list)
      list.uniq { |p| (p['email'] || p['name']).downcase }
    end

    def from_patches(texts)
      people = texts.flat_map do |text|
        head, rest = text.split(/\r?\n\r?\n/, 2)
        msg = rest.to_s.lines.take_while { |l| l.chomp != '---' }
        patch_from(head).map { |a| parse_address(a) } +
          msg.filter_map { |l| (m = l.strip.match(TRAILER)) && parse_address(m[2]) }
      end
      dedup(people.filter_map { |p| normalize(p) }.reject { |p| p['email']&.casecmp?(HACKORUM) || noreply?(p) })
    end

    def patch_from(head)
      head.to_s.gsub(/\r?\n[ \t]+/, ' ').lines.filter_map do |l|
        decode_header(l.chomp[/\AFrom:[ \t]*(.*)/i, 1]) if l.match?(/\AFrom:/i)
      end
    end

    def hackorum_only?(texts)
      emails = texts.flat_map { |t| patch_from(t.split(/\r?\n\r?\n/, 2).first).map { |a| parse_address(a)&.dig('email') } }
      !texts.empty? && !emails.empty? && emails.all? { |e| e&.casecmp?(HACKORUM) }
    end

    def from_messages(messages, until_time)
      msgs = messages.select { |m| until_time.nil? || (t = parse_time(m['created_at'])) && t <= until_time }
      people = msgs.filter_map { |m| normalize(m['sender']) }
      dedup(people.reject { |s| noreply?(s) })
    end

    def parse_time(str)
      Time.iso8601(str.to_s)
    rescue ArgumentError
      nil
    end

    def poster(messages, version)
      return nil if version < 1

      normalize(messages[version - 1]&.dig('sender'))
    end

    def from_commit(name, email, body)
      trailers = body.to_s.lines.filter_map { |l| (m = l.strip.match(TRAILER)) && [m[1].downcase, parse_address(m[2])] }
      git = normalize({ 'name' => name, 'email' => email })
      git = nil if trailers.any? { |k, _| k == 'author' }
      dedup([git, *trailers.map { |_, p| normalize(p) }].compact.reject { |p| noreply?(p) })
    end

    def from_pr_discussion(text)
      lines = text.lines
      author = lines[1].to_s[/\AAuthor:[ \t]*(\S+)/, 1]
      authors = author ? [{ 'name' => author }] : []
      logins = lines.filter_map { |l| l[/\A--- (\S+) (?:\(|\[|on )/, 1] }
      parts = ([author] + logins).compact.reject { |l| bot?(l) }.map { |l| { 'name' => l } }
      [authors, dedup(parts)]
    end

    def bot?(login)
      BOTS.include?(login) || login.end_with?('[bot]') || login.start_with?('app/')
    end
  end
end
