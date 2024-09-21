(ns bittorrent.downloader
  "Downloads pieces from several peers at once. Pieces sit in a shared queue
  and each peer gets its own thread that takes the next one. If a peer fails,
  its piece goes back in the queue for another peer, and that peer is dropped."
  (:require [bittorrent.peer :as peer]
            [bittorrent.torrent :as torrent]
            [bittorrent.tracker :as tracker]
            [clojure.java.io :as io])
  (:import (java.io Closeable IOException)
           (java.nio ByteBuffer)
           (java.nio.channels FileChannel)
           (java.nio.file OpenOption StandardOpenOption)
           (java.util Collection)
           (java.util.concurrent LinkedBlockingDeque TimeUnit)
           (java.util.concurrent.atomic AtomicInteger)))

(set! *warn-on-reflection* true)

(def ^:private max-peers 5)

(defn- work
  "One peer's thread: takes pieces off the queue until none are left."
  [torrent peer with-extensions? ^LinkedBlockingDeque queue ^AtomicInteger remaining ^FileChannel file offset-override]
  (try
    (with-open [^Closeable connection (peer/open peer (:info-hash torrent) with-extensions?)]
      (while (pos? (.get remaining))
        ;; Poll rather than take, so we notice when other workers have finished everything.
        (when-let [index (.poll queue 200 TimeUnit/MILLISECONDS)]
          (try
            (let [index (long index)
                  piece (peer/download-piece connection index
                                             (torrent/size-of-piece torrent index)
                                             (nth (:piece-hashes torrent) index))
                  offset (if (>= offset-override 0) offset-override (* index (:piece-length torrent)))]
              (.write file (ByteBuffer/wrap piece) (long offset)) ; positional writes are safe from several threads
              (.decrementAndGet remaining))
            (catch Exception e
              (.addFirst queue index) ; someone else can have a go
              (throw e))))))
    (catch InterruptedException _
      (.interrupt (Thread/currentThread)))
    (catch Exception e
      (.println System/err (str "Giving up on peer " (tracker/describe peer) ": " (.getMessage e))))))

(defn- download
  "Writes each piece to the file as soon as it arrives. offset-override 0 puts
  everything at the start, for single-piece downloads. -1 puts each piece at
  its real place in the file."
  [torrent peers with-extensions? pieces output offset-override]
  (when (empty? peers)
    (throw (IOException. "the tracker didn't give us any peers")))
  (let [queue (LinkedBlockingDeque. ^Collection (vec pieces))
        remaining (AtomicInteger. (count pieces))]
    (with-open [file (FileChannel/open (.toPath (io/file output))
                                       (into-array OpenOption [StandardOpenOption/CREATE
                                                               StandardOpenOption/WRITE
                                                               StandardOpenOption/TRUNCATE_EXISTING]))]
      (let [workers (mapv (fn [peer]
                            (doto (Thread. ^Runnable #(work torrent peer with-extensions? queue remaining file offset-override))
                              (.start)))
                          (take max-peers peers))]
        (run! #(.join ^Thread %) workers)))
    (when (pos? (.get remaining))
      (throw (IOException. (str "every peer failed with " (.get remaining) " piece(s) still missing"))))))

(defn download-piece [torrent peers with-extensions? index output]
  (download torrent peers with-extensions? [index] output 0))

(defn download-all [torrent peers with-extensions? output]
  (download torrent peers with-extensions? (range (count (:piece-hashes torrent))) output -1))
