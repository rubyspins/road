# The outbox example's one program, on CRuby (bundle exec ruby app.rb ...) and as a native
# binary (road-build app.rb -o build/outbox). Each command opens its own connection, as a
# separate process does. OUTBOX_DB and OUTBOX_SINK name the database and the receiver.
#
#   app migrate              create the tables
#   app book NAME [--fail]   a booking and its outbox row in one transaction
#   app once WORKER          claim and deliver one due row
#   app drain WORKER         until nothing is due
#   app work WORKER          Road::Worker's loop: until SIGTERM or SIGINT
#   app status               every outbox row: key=status/attempts
require "road/worker"
require_relative "outbox"

def database = Outbox.open(ENV.fetch("OUTBOX_DB", "outbox.sqlite3"))
def sink = Sink.new(ENV.fetch("OUTBOX_SINK", "sink"), ENV.fetch("OUTBOX_SINK_FAIL", ""))
def crash = ENV.fetch("OUTBOX_CRASH", "")

command = ARGV.length > 0 ? ARGV[0] : "status"
arg = ARGV.length > 1 ? ARGV[1] : "worker"
status = 0
case command
when "migrate"
  db = database
  puts "migrated to #{Outbox.migrate(db)}"
  db.close
when "book"
  db = database
  begin
    puts "booked #{Outbox.book(db, arg, ARGV.include?("--fail"))}"
  rescue ArgumentError => e
    puts "not booked: #{e.message}"
    status = 1
  end
  db.close
when "once"
  db = database
  puts Outbox.work_one(db, sink, arg, crash) || "nothing due"
  db.close
when "drain"
  db = database
  receiver = sink
  while (done = Outbox.work_one(db, receiver, arg, crash))
    puts done
    $stdout.flush
  end
  db.close
when "work"
  db = database
  receiver = sink
  worker = Road::Worker.new("outbox #{arg}", interval: 0.1)
  status = worker.run do
    done = Outbox.work_one(db, receiver, arg, crash)
    if done
      puts done
      $stdout.flush
    end
    !done.nil?
  end
  db.close
when "status"
  db = database
  puts Outbox.summary(db)
  db.close
else
  puts "unknown command #{command}"
  status = 2
end
exit status
