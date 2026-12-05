#!/bin/sh

clear
echo "> crystal run --release bench/million_timers.cr -- epoll 1000000"
crystal run --release bench/million_timers.cr -- epoll 1000000
echo
echo
echo "> crystal run --release bench/ping_pongs.cr -- io_uring 100000"
crystal run --release bench/ping_pongs.cr -- io_uring 100000
echo
echo
echo "> crystal run --release bench/async_pummel.cr -- auto 4 1000000"
crystal run --release bench/async_pummel.cr -- auto 4 1000000
echo
echo
echo "> crystal run --release bench/async.cr -- auto 4 1000000"
crystal run --release bench/async.cr -- auto 4 1000000
echo
echo
echo "> crystal run --release bench/ping_udp.cr -- auto 500000"
crystal run --release bench/ping_udp.cr -- auto 500000
echo
echo
echo "> crystal run --release bench/udp_pummel.cr -- auto 1000000"
crystal run --release bench/udp_pummel.cr -- auto 1000000
echo
echo
echo "> crystal run --release bench/runner.cr -- auto 200000 8"
crystal run --release bench/runner.cr -- auto 200000 8
echo
echo