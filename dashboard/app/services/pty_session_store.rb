# The running terminals by app and type, such as "stampinup__console". Only in memory: they
# end together with the server. The list itself is in config/application.rb, because the
# classes in app/ are replaced when code changes, and terminals must outlive that.
class PtySessionStore
  class << self
    def find(key) = running[key]

    def add(key, session)
      running[key] = session
    end

    # { "avon" => ["console", "logs"] }: which terminals are running, with or without an open tab.
    def types_by_client
      running.keys.map { |key| key.split("__", 2) }.group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
    end

    private

    def running
      Rails.configuration.x.terminals.tap do |sessions|
        sessions.each_pair { |key, session| sessions.delete_pair(key, session) if session.ended? }
      end
    end
  end
end
