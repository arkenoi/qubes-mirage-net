(* New for qubes-mirage-net's native test of the client side: a stand-in for
   mirage-xen's Xen_os, with the XenStore client on the store in memory. *)
module Xs = Xs_client_lwt.Client (Xs_store.IO)
