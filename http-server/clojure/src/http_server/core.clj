(ns http-server.core
  (:gen-class)
  (:require [http-server.routes :as routes]
            [http-server.server :as server])
  (:import (java.io IOException)
           (java.nio.file Path)))

(set! *warn-on-reflection* true)

(defn- port
  "4221, unless the PORT environment variable says otherwise (handy for running
  several servers side by side locally)."
  []
  (if-let [port (System/getenv "PORT")]
    (Long/parseLong port)
    4221))

(defn- exit-with [message]
  (binding [*out* *err*]
    (println message))
  (System/exit 1))

(defn- parse-args
  "Returns the --directory as a Path, or nil when it wasn't given."
  [args]
  (loop [[arg & more] args
         directory nil]
    (cond
      (nil? arg) directory
      (and (= arg "--directory") more) (recur (next more) (Path/of ^String (first more) (make-array String 0)))
      :else (exit-with "usage: ./your_program.sh [--directory <dir>]"))))

(defn -main [& args]
  (let [directory (parse-args args)]
    (try
      (server/serve (routes/routes directory) (port))
      (catch IOException e
        (exit-with (str "Server stopped: " (.getMessage e)))))))
