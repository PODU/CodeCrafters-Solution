(ns sqlite.cursor
  "Reads big-endian numbers and SQLite varints out of a byte array, moving
  forward as it goes. A cursor is a map of :data and :position, a volatile."
  (:refer-clojure :exclude [take]))

(set! *warn-on-reflection* true)

(defn cursor [data position]
  {:data data :position (volatile! (long position))})

(defn position ^long [{:keys [position]}]
  @position)

(defn u8 ^long [{:keys [^bytes data position]}]
  (let [p (long @position)]
    (vreset! position (inc p))
    (bit-and (aget data p) 0xFF)))

(defn u16 ^long [cursor]
  (bit-or (bit-shift-left (u8 cursor) 8) (u8 cursor)))

(defn u32 ^long [cursor]
  (bit-or (bit-shift-left (u16 cursor) 16) (u16 cursor)))

(defn signed
  "A signed big-endian integer of 1 to 8 bytes, as used in records."
  ^long [{:keys [^bytes data position] :as cursor} bytes]
  (let [p (long @position)
        first-byte (long (aget data p))] ; the first byte keeps its sign
    (vreset! position (inc p))
    (loop [value first-byte
           i 1]
      (if (< i (long bytes))
        (recur (bit-or (bit-shift-left value 8) (u8 cursor)) (inc i))
        value))))

(defn varint
  "A varint is 1 to 9 bytes. Each of the first eight bytes gives 7 bits and
  uses its high bit to say \"more follows\". A ninth byte, if there is one,
  gives all 8 of its bits."
  ^long [cursor]
  (loop [value 0
         i 0]
    (if (= i 8)
      (bit-or (bit-shift-left value 8) (u8 cursor))
      (let [b (u8 cursor)
            value (bit-or (bit-shift-left value 7) (bit-and b 0x7F))]
        (if (zero? (bit-and b 0x80))
          value
          (recur value (inc i)))))))

(defn take
  "The next length bytes, as a new array."
  ^bytes [{:keys [^bytes data position]} length]
  (let [p (long @position)
        length (long length)
        bytes (byte-array length)]
    (System/arraycopy data p bytes 0 length)
    (vreset! position (+ p length))
    bytes))
