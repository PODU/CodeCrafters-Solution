(ns dns-server.core
  (:gen-class)
  (:require [dns-server.server :as server])
  (:import (java.io IOException)
           (java.net InetSocketAddress)))

(set! *warn-on-reflection* true)

(defn- port
  "2053, unless the PORT environment variable says otherwise (handy for running
  several servers side by side locally)."
  []
  (if-let [port (System/getenv "PORT")]
    (Long/parseLong port)
    2053))

(defn- exit-with [message]
  (binding [*out* *err*]
    (println message))
  (System/exit 1))

(defn- parse-address
  "\"1.2.3.4:53\". The port is split off at the last colon."
  ^InetSocketAddress [^String address]
  (let [colon (.lastIndexOf address ":")]
    (if (neg? colon)
      (InetSocketAddress. address 53)
      (InetSocketAddress. (subs address 0 colon) (Integer/parseInt (subs address (inc colon)))))))

(defn- parse-args
  "Returns the --resolver address, or nil when it wasn't given."
  [args]
  (loop [[arg & more] args
         upstream nil]
    (cond
      (nil? arg) upstream
      (and (= arg "--resolver") more) (recur (next more) (parse-address (first more)))
      :else (exit-with "usage: ./your_program.sh [--resolver <ip>:<port>]"))))

(defn -main [& args]
  (let [upstream (parse-args args)]
    (try
      (server/serve upstream (port))
      (catch IOException e
        (exit-with (str "Server stopped: " (.getMessage e)))))))
