(ns sqlite.core
  (:gen-class)
  (:require [clojure.string :as str]
            [sqlite.database :as database]
            [sqlite.query :as query]
            [sqlite.sql :as sql])
  (:import (clojure.lang ExceptionInfo)
           (java.io BufferedWriter IOException OutputStreamWriter)
           (java.nio.charset StandardCharsets)))

(set! *warn-on-reflection* true)

(defn- exit-with [message]
  (binding [*out* *err*]
    (println message))
  (System/exit 1))

(defn- dbinfo [db]
  (let [tables (count (filter #(= "table" (:type %)) (database/schema db)))]
    (print (str "database page size: " (:page-size db) "\n"))
    (print (str "number of tables: " tables "\n"))))

(defn- tables
  "Like the sqlite3 shell: sorted, and without SQLite's own sqlite_ tables."
  [db]
  (let [names (->> (database/schema db)
                   (filter #(and (= "table" (:type %)) (not (str/starts-with? (:name %) "sqlite_"))))
                   (map :name)
                   sort)]
    (print (str (str/join " " names) "\n"))))

(defn- run [db ^String command]
  (case command
    ".dbinfo" (dbinfo db)
    ".tables" (tables db)
    (if (str/starts-with? command ".")
      (throw (query/error (str "unknown command: " command)))
      (query/run db (sql/parse-select command)))))

(defn -main [& args]
  (when (< (count args) 2)
    (exit-with "usage: ./your_program.sh <database path> <command>"))
  (let [[path ^String command] args
        ;; Lines end in "\n" even on Windows, the way the sqlite3 shell prints them,
        ;; which is why everything is printed with print rather than println.
        out (BufferedWriter. (OutputStreamWriter. System/out StandardCharsets/UTF_8))
        fail (fn [^Exception e]
               (.flush out)
               (exit-with (str "Error: " (.getMessage e))))]
    (try
      (with-open [db (database/open path)]
        (binding [*out* out]
          (run db (.strip command)))
        (.flush out))
      (catch ExceptionInfo e (fail e))
      (catch IllegalArgumentException e (fail e))
      (catch IOException e (fail e)))))
