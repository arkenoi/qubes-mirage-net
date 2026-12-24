(* New for qubes-mirage-net's native test of the client side: a stand-in for
   mirage-xen's Xen_os: test-netback's, for the rings, with the XenStore
   client on the store in memory. *)
include Xen_os_rings
module Xs = Xs_client_lwt.Client (Xs_store.IO)
module Device_state = Device_state
