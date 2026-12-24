(* When a transmitter stands still: frames wait in the ring, nothing stops
   the card sending them, and for [limit_ns] it has neither gone on in the
   ring nor finished a frame. Only the decision, which the driver asks for
   once a second (nic.ml, [tx_stands_still]) and acts on. *)

let limit_ns = 5_000_000_000L

(* From one restart of the card to the next, at the least: each costs the
   seconds the link takes to come back, and a card it does not help must not
   be restarted all the time. *)
let restart_every_ns = 60_000_000_000L

type t = {
  mutable head : int; (* where the card stood when the time began; -1: no time runs *)
  mutable since : int64;
  mutable said : bool; (* the stall that lasts is counted already *)
  mutable stalls : int;
  mutable restarts : int;
  mutable restarted : int64; (* the last of them *)
}

let create () = { head = -1; since = 0L; said = false; stalls = 0; restarts = 0; restarted = 0L }

(* The link has changed, or the card was restarted: no time runs. *)
let start_over t =
  t.head <- -1;
  t.said <- false

type verdict =
  | Fine
  | Stall (* begins: say so, no more, as the last restart is not a minute old *)
  | Restart (* the card, which stands still *)

(* [held]: frames are not expected to leave: none waits, the link is down or
   was since the last sample, or the other end has asked for a pause.
   [moved]: a frame was finished since the last sample (the head alone could
   have gone round the ring to where it was). *)
let look t ~now ~held ~moved ~head =
  if held then (start_over t; Fine)
  else if moved || head <> t.head then begin
    t.head <- head;
    t.since <- now;
    t.said <- false;
    Fine
  end
  else if Int64.sub now t.since < limit_ns then Fine
  else begin
    let first = not t.said in
    if first then t.stalls <- t.stalls + 1;
    if t.restarts > 0 && Int64.sub now t.restarted < restart_every_ns then begin
      t.said <- true;
      if first then Stall else Fine
    end
    else begin
      t.restarts <- t.restarts + 1;
      t.restarted <- now;
      start_over t;
      Restart
    end
  end
