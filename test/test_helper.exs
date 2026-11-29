# Live tests call the public drand relays; run them with `mix test.live`.
ExUnit.start(exclude: [:live])
