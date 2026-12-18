//// The time-travel sample of docs/upgrading.md, with an `apply` that gets
//// bare events.

import waggle

fn apply(total: Int, n: Int) -> Int {
  total + n
}

pub fn time_travel(log, other) {
  // 0.3
  let assert Ok(past) = waggle.state_at(log, 0, apply, 2)
  let assert Ok(Nil) = waggle.fork(log, 2, other)
  past
}
