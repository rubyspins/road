# CRuby only: verifies Road::Semaphore concurrency cap on Argon2id derivations and
# checks the CRuby backend directly.
require "timeout"
require_relative "../../lib/road/password"

def expect(label, actual, expected)
  raise "#{label}: expected #{expected.inspect}, got #{actual.inspect}" unless actual == expected
end

# 1. Semaphore bounds concurrent callers strictly to limit (2).
sem = Road::Semaphore.new(2)
lock = Mutex.new
active = 0
peak = 0
threads = (1..6).map do
  Thread.new do
    sem.acquire do
      lock.synchronize do
        active += 1
        peak = active if active > peak
      end
      sleep 0.04
      lock.synchronize { active -= 1 }
    end
  end
end
threads.each(&:join)
expect("semaphore peak <= 2", peak <= 2 && peak >= 2, true)
puts "semaphore concurrency bound ok: peak=#{peak} limit=#{sem.limit}"

# 2. If Argon2 is available on CRuby, verify concurrent digest/verify through ARGON2_GATE.
if Road::Password.argon2_available?
  Road::Password.use(:argon2id, memory: 19_456, iterations: 2, parallelism: 1, max_concurrent: 2)
  axum = "$argon2id$v=19$m=19456,t=2,p=1$YXh1bV9zYWx0XzE2Ynl0ZQ$nWUnH5GUrJbvUgaL5NuRUYDs4oJHvfsn2MfZphg5J8o"
  results = (1..4).map do |i|
    Thread.new do
      pw = "pw-#{i}"
      h = Road::Password.digest(pw)
      Road::Password.verify(pw, h) && Road::Password.verify("correct horse 馬", axum)
    end
  end.map(&:value)
  expect("concurrent argon2 threads", results, [true, true, true, true])
  Road::Password.use(:pbkdf2)
else
  begin
    Road::Password.use(:argon2id)
    raise "expected UnsupportedError"
  rescue Road::Password::UnsupportedError
    nil
  end
end
puts "cruby concurrent argon2 ok"
