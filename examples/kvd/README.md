`kvd` is a persistence demo with no authentication. It listens on
`127.0.0.1:8181` by default. Keep it on loopback; an explicit public address
exposes reads, writes and deletes to everyone who can reach it.

Requests are capped at 2 MiB, keys at 4 KiB and values at 1 MiB. Range returns
at most 1000 entries and 2 MiB of keys and values, with `more` indicating a
truncated page. It caches a sorted snapshot until the next successful write;
the first Range after a write still scans the database. Disk usage is not
bounded and writes use leveldb's default asynchronous durability.
