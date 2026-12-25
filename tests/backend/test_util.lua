#!/usr/bin/env lua
-- Unit tests for util.lua (pure helpers).
local HERE = (debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$")) or "."
local LIBDIR = os.getenv("DEVPORTAL_LIB_DIR") or error("DEVPORTAL_LIB_DIR not set")
package.path = LIBDIR .. "/?.lua;" .. package.path

local T = dofile(HERE .. "/tests.lua")
local util = require "util"

T.section("IPv4 validation")
T.eq(util.is_ipv4("192.168.1.161"), true, "valid lan ip")
T.eq(util.is_ipv4("10.10.10.128"), true, "valid alias ip")
T.eq(util.is_ipv4("0.0.0.0"), true, "zero ip")
T.eq(util.is_ipv4("255.255.255.255"), true, "broadcast ip")
T.eq(util.is_ipv4("192.168.1"), false, "short")
T.eq(util.is_ipv4("192.168.1.256"), false, "octet > 255")
T.eq(util.is_ipv4("192.168.1.01"), false, "leading zero")
T.eq(util.is_ipv4("192.168.1.1 "), false, "trailing space")
T.eq(util.is_ipv4(""), false, "empty")
T.eq(util.is_ipv4("192.168.1.1.1"), false, "five octets")
T.eq(util.is_ipv4("a.b.c.d"), false, "letters")
T.eq(util.is_ipv4("192.168.1.-1"), false, "negative")
T.eq(util.is_ipv4(nil), false, "nil")
T.eq(util.is_ipv4(123), false, "number")

T.section("IPv4 conversion / ranges")
T.eq(util.ip_to_int("192.168.1.1"), 3232235777, "192.168.1.1 int")
T.eq(util.ip_to_int("10.10.10.128"), 168430208, "10.10.10.128 int")
T.eq(util.int_to_ip(3232235777), "192.168.1.1", "int to ip")
T.eq(util.int_to_ip(168430208), "10.10.10.128", "alias int to ip")
T.eq(util.int_to_ip(util.ip_to_int("172.16.5.9")), "172.16.5.9", "roundtrip")
T.eq(util.ip_to_int("nope"), nil, "invalid int nil")
T.eq(util.is_lan_host("192.168.1.1"), true, ".1 in range")
T.eq(util.is_lan_host("192.168.1.254"), true, ".254 in range")
T.eq(util.is_lan_host("192.168.1.252"), true, ".252 in range (bindable checked elsewhere)")
T.eq(util.is_lan_host("192.168.1.0"), false, ".0 excluded")
T.eq(util.is_lan_host("192.168.1.255"), false, ".255 excluded")
T.eq(util.is_lan_host("192.168.2.5"), false, "other subnet")
T.eq(util.is_lan_host("10.10.10.252"), false, "10.x not LAN host")
T.eq(util.is_mgmt_host("10.10.10.252"), true, "mgmt .252")
T.eq(util.is_mgmt_host("10.10.10.255"), false, "mgmt broadcast excluded")
T.eq(util.is_mgmt_host("10.10.10.0"), false, "mgmt network excluded")

T.section("to_bool")
T.eq(util.to_bool(true), true, "true")
T.eq(util.to_bool(1), true, "1")
T.eq(util.to_bool("1"), true, "str 1")
T.eq(util.to_bool("true"), true, "str true")
T.eq(util.to_bool("on"), true, "on")
T.eq(util.to_bool(false), false, "false")
T.eq(util.to_bool(0), false, "0")
T.eq(util.to_bool("0"), false, "str 0")
T.eq(util.to_bool("false"), false, "str false")
T.eq(util.to_bool("off"), false, "off")
T.eq(util.to_bool("maybe"), nil, "nil for garbage")
T.eq(util.to_bool(nil), nil, "nil input")

T.section("iso8601")
local stamp = 1798220000
local iso = util.iso8601(stamp)
T.match(iso, "^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d[+-]%d%d:%d%d$", "iso8601 shape")
T.match(iso, "T", "has T")

T.section("sh_quote / run_capture")
T.eq(util.sh_quote("abc"), "'abc'", "plain quote")
T.eq(util.sh_quote("a'b"), "'a'\\''b'", "embedded quote")
local out, code = util.run_capture("echo hello; exit 0")
T.contains(out, "hello", "run_capture captures stdout")
T.eq(code, 0, "run_capture ok code")
out, code = util.run_capture("echo oops >&2; exit 3")
T.contains(out, "oops", "run_capture captures stderr")
T.eq(code, 3, "run_capture error code")

T.section("uci_unquote / parse_uci_config")
T.eq(util.uci_unquote("'xiaomi-gw'"), "xiaomi-gw", "single quoted")
T.eq(util.uci_unquote("'it'\\''s'"), "it's", "uci escaped quote")
T.eq(util.uci_unquote('"a \\"b\\""'), 'a "b"', "double quoted")
T.eq(util.uci_unquote("plain"), "plain", "unquoted")
local sections = util.parse_uci_config([[
# comment
config devportal 'main'
	option enabled '1'
	option pool_start '10.10.10.128'
	list foo 'bar'

config system 'homeassistant'
	option ip '10.10.10.253'
	option name 'HomeAssistant'
]])
T.eq(#sections, 2, "two sections")
T.eq(sections[1].type, "devportal", "section type")
T.eq(sections[1].name, "main", "section name")
T.eq(sections[1].options.enabled, "1", "option enabled")
T.eq(sections[1].options.pool_start, "10.10.10.128", "option pool_start")
T.eq(sections[1].lists.foo[1], "bar", "list value")
T.eq(sections[2].type, "system", "system section")
T.eq(sections[2].options.name, "HomeAssistant", "label")

T.section("copy")
local src = { a = { b = 1 }, list = { 1, 2 } }
local dst = util.copy(src)
dst.a.b = 2
dst.list[1] = 9
T.eq(src.a.b, 1, "deep copy nested table")
T.eq(src.list[1], 1, "deep copy list")

T.finish("test_util")
