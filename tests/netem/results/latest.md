| Scenario | Call survived | Voice protected | Accept to both hearing (ms) | Recovery after the link returned (ms) | Audio made up, Bob / Alice (%) | Bob round trip (ms) | Bob audio in (kbit/s) | Bob video in (kbit/s) | Bob smallest video | Bob video frozen (s) | Bob route | Error |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| low_bandwidth | yes | yes | 1901 |  | 0 / 0 | 105 | 36.1 | 101.6 | 320x180@5 | 0 | udp |  |
| low_bandwidth_deep_queue | yes | yes | 1855 |  | 2.73 / 0 | 72 | 35.9 | 0 | 320x180@12 | 0 | udp |  |
| high_latency_jitter | yes | yes | 6470 |  | 0.12 / 0.16 | 531 | 37 | 216.9 | 320x180@14 | 0.92 | udp |  |
