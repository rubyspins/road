# Password hashing for apps that keep their own accounts, on both runtimes. Opt in:
#
#   require "road/password"
#   stored = Road::Password.digest(password)           # at sign-up or password change
#   Road::Password.verify(password, stored)            # => true or false, at login
#   Road::Password.needs_rehash?(stored)                # => true: digest it again now
#
# PBKDF2-HMAC-SHA256 through OpenSSL (the system libcrypto natively, via Spinel's openssl
# package; scrypt and Argon2 are not available there), 600,000 iterations as OWASP's
# Password Storage Cheat Sheet recommends for PBKDF2-HMAC-SHA256, a random 16-byte salt
# per password and a 32-byte key. The stored string names its scheme and cost, so the
# cost can rise later without breaking old records:
#
#   $pbkdf2-sha256$i=600000$<salt, base64url>$<key, base64url>
#
# verify re-derives the key with the stored salt and cost and compares in constant time.
# It answers false, never raises, for a malformed or foreign string, and refuses costs
# outside 1,000..10,000,000 iterations, so a tampered record cannot pin a worker.
# Passwords are bytes: no Unicode normalization (normalize in the app if its forms may
# send composed and decomposed text). An empty password, or one over 4096 bytes, is not
# digested (ArgumentError) and never verifies. Nothing here logs.
require "openssl"
require "securerandom"
require_relative "secure"

class Road
  module Password
    SCHEME = "pbkdf2-sha256"
    ITERATIONS = 600_000
    MIN_ITERATIONS = 1_000
    MAX_ITERATIONS = 10_000_000
    SALT_BYTES = 16
    KEY_BYTES = 32
    MAX_PASSWORD_BYTES = 4096
    MAX_STORED = 200 # bytes: far above any string digest writes

    def self.digest(password, iterations: ITERATIONS)
      raise ArgumentError, "password must be a non-empty String of at most #{MAX_PASSWORD_BYTES} bytes" unless usable?(password)
      unless iterations.is_a?(Integer) && iterations >= MIN_ITERATIONS && iterations <= MAX_ITERATIONS
        raise ArgumentError, "iterations must be an Integer from #{MIN_ITERATIONS} to #{MAX_ITERATIONS}"
      end
      format_digest(password, SecureRandom.random_bytes(SALT_BYTES), iterations)
    end

    def self.verify(password, stored)
      return false unless usable?(password)
      parsed = parse(stored)
      return false if parsed.nil?
      salt, iterations, = parsed
      Road.secure_compare(format_digest(password, salt, iterations), stored)
    end

    # True when stored is invalid or below today's cost: digest the password again
    # (right after a successful verify, the only time the plain password is at hand).
    def self.needs_rehash?(stored)
      parsed = parse(stored)
      parsed.nil? || parsed[1] < ITERATIONS
    end

    # [salt bytes, iterations, key bytes], or nil when stored is not a digest this
    # module wrote (any scheme, cost or length outside the bounds above).
    def self.parse(stored)
      return nil unless stored.is_a?(String) && stored.bytesize <= MAX_STORED
      stored = stored.b
      parts = stored.split("$", -1)
      return nil unless parts.length == 5 && parts[0].empty? && parts[1] == SCHEME && parts[2].start_with?("i=")
      count = parts[2][2, parts[2].length - 2]
      return nil unless !count.empty? && count.length <= 8 && Road.digits?(count) && !count.start_with?("0")
      iterations = count.to_i
      return nil if iterations < MIN_ITERATIONS || iterations > MAX_ITERATIONS
      salt = Road.unbase64url(parts[3])
      key = Road.unbase64url(parts[4])
      return nil if salt.nil? || key.nil? || salt.bytesize != SALT_BYTES || key.bytesize != KEY_BYTES
      [salt, iterations, key]
    end

    def self.usable?(password)
      password.is_a?(String) && !password.empty? && password.bytesize <= MAX_PASSWORD_BYTES
    end

    def self.format_digest(password, salt, iterations)
      key = OpenSSL::KDF.pbkdf2_hmac(password, salt: salt, iterations: iterations, length: KEY_BYTES, hash: "SHA256")
      "$#{SCHEME}$i=#{iterations}$#{Road.base64url(salt)}$#{Road.base64url(key)}"
    end
  end
end
