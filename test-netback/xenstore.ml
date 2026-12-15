(* New for qubes-mirage-net's native netback test: netif.ml ends with
   [Make (Xenstore.Make (Xen_os.Xs))]; this hands it the test's
   configuration instead of XenStore. The test itself uses
   [Netif.Make (Fake_conf)]. *)
module Make (_ : sig end) = Fake_conf
