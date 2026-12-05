module Xev
  # Resolves host names without blocking the loop.
  #
  # `getaddrinfo` has no asynchronous form, so the lookup runs on the loop's
  # thread pool and the callback runs on the loop's thread.
  #
  # ```
  # Xev::DNS.resolve(loop, c, "example.com", 443) do |_, _, result|
  #   case result
  #   in Array     then puts result.first.ip_address
  #   in Exception then puts "lookup failed: #{result.message}"
  #   end
  #   nil
  # end
  # ```
  module DNS
    # Looks up *host* and *service* (a port number or name) and runs *block*
    # with the addresses found or the error. *type* defaults to stream
    # sockets so each address appears once.
    #
    # Canceling the completion does not stop a lookup already running; it
    # finishes in the background and its result is dropped.
    def self.resolve(loop : Loop, c : Completion, host : String, service : Int32 | String | Nil = nil,
                     family : ::Socket::Family = ::Socket::Family::UNSPEC,
                     type : ::Socket::Type = ::Socket::Type::STREAM,
                     protocol : ::Socket::Protocol = ::Socket::Protocol::IP,
                     &block : Loop, Completion, Array(::Socket::Addrinfo) | Exception -> Action?) : Nil
      outcome : Array(::Socket::Addrinfo) | Exception | Nil = nil
      task = -> : Int32 do
        begin
          outcome = ::Socket::Addrinfo.resolve(host, service, family, type, protocol)
          0
        rescue ex
          outcome = ex
          -1
        end
      end
      loop.work(c, task) do |l, comp, r|
        if r.canceled?
          next block.call(l, comp, Error.new(Op::Work, Errno::ECANCELED))
        end
        block.call(l, comp, outcome.not_nil!)
      end
    end
  end
end
