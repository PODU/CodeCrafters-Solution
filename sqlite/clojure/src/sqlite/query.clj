(ns sqlite.query
  "Runs a SELECT against one table, using an index when the WHERE clause allows it."
  (:require [clojure.string :as str]
            [sqlite.btree :as btree]
            [sqlite.database :as database]
            [sqlite.records :as records]
            [sqlite.sql :as sql]
            [sqlite.values :as values])
  (:import (java.util Locale)))

(set! *warn-on-reflection* true)

(defn error
  "The exception for mistakes in the query itself, like a table that doesn't exist."
  [message]
  (ex-info message {:type ::error}))

(defn- same-name? [^String a ^String b]
  (.equalsIgnoreCase a b))

(defn- column-index
  "Where the named column is in the table, or nil if it isn't there."
  [definition name]
  (first (keep-indexed (fn [i column] (when (same-name? column name) i))
                       (:columns definition))))

(defn- rowid-name? [^String name]
  (contains? #{"rowid" "oid" "_rowid_"} (.toLowerCase name Locale/ROOT)))

(defn- check-columns [expr definition]
  (case (:type expr)
    :column (let [name (:name expr)]
              (when (and (nil? (column-index definition name)) (not (rowid-name? name)))
                (throw (error (str "no such column: " name)))))
    :binary (do (check-columns (:left expr) definition)
                (check-columns (:right expr) definition))
    nil))

(defn- expand-star [columns definition]
  (into []
        (mapcat (fn [column]
                  (if (= :star (:type column))
                    (map (fn [name] {:type :column :name name}) (:columns definition))
                    [column])))
        columns))

;; A row is a map of :rowid, :values (as decoded) and :definition, the table's
;; parsed CREATE TABLE.

(defn- column-value
  "One column of a row, with the INTEGER PRIMARY KEY column filled in from the rowid."
  [{:keys [rowid values definition]} name]
  (let [index (column-index definition name)]
    (cond
      (nil? index) rowid ; check-columns already made sure this is rowid, oid or _rowid_
      (= index (:rowid-alias definition)) rowid
      :else
      ;; Rows written before an ALTER TABLE ADD COLUMN are short the new columns.
      (let [value (get values index)]
        (if (and (instance? Long value) (sql/real? definition index))
          (double value)
          value)))))

(defn- true-value? [value]
  (cond
    (nil? value) false
    (number? value) (not (zero? (double value)))
    (string? value) (try
                      (not (zero? (Double/parseDouble (.strip ^String value))))
                      (catch NumberFormatException _
                        false))
    :else false))

(defn- compare-values [operator a b]
  (when (and (some? a) (some? b)) ; anything compared with NULL is unknown
    (let [comparison (values/compare-loosely a b)]
      (if (case operator
            "=" (zero? comparison)
            "!=" (not (zero? comparison))
            "<" (neg? comparison)
            "<=" (not (pos? comparison))
            ">" (pos? comparison)
            ">=" (not (neg? comparison))
            (throw (IllegalStateException. (str "unknown operator " operator))))
        1
        0))))

(defn- evaluate
  "Booleans come out as 1, 0 or nil (unknown), as in SQL."
  [expr row]
  (case (:type expr)
    :column (column-value row (:name expr))
    :literal (:value expr)
    :binary (let [{:keys [operator left right]} expr]
              (case operator
                "AND" (let [a (evaluate left row)]
                        (if (and (some? a) (not (true-value? a)))
                          0
                          (let [b (evaluate right row)]
                            (cond
                              (and (some? b) (not (true-value? b))) 0
                              (or (nil? a) (nil? b)) nil
                              :else 1))))
                "OR" (let [a (evaluate left row)]
                       (if (true-value? a)
                         1
                         (let [b (evaluate right row)]
                           (cond
                             (true-value? b) 1
                             (or (nil? a) (nil? b)) nil
                             :else 0))))
                (compare-values operator (evaluate left row) (evaluate right row))))
    (throw (IllegalStateException. (str "can't evaluate " expr " per row")))))

(defn- string-literal? [expr]
  (and (= :literal (:type expr)) (string? (:value expr))))

(defn- column-named? [expr column]
  (and (= :column (:type expr)) (same-name? (:name expr) column)))

(defn- equality-key
  "If every matching row must have column = some literal, returns that literal.
  That holds for \"column = literal\" on its own, or as one side of an AND."
  [where column]
  (when (= :binary (:type where))
    (let [{:keys [operator left right]} where]
      (case operator
        "AND" (or (equality-key left column) (equality-key right column))
        ;; Text keys only: the index stores numbers and text differently, and a
        ;; numeric literal against a text column would need type conversions.
        "=" (cond
              (and (column-named? left column) (string-literal? right)) (:value right)
              (and (column-named? right column) (string-literal? left)) (:value left))
        nil))))

(defn- usable-index
  "The first index that pins the WHERE clause to one key, as [schema-entry key], or nil."
  [schema table where]
  (first (keep (fn [{entry-type :type :keys [sql table-name] :as entry}]
                 ;; Indexes without SQL are SQLite's own, for UNIQUE constraints.
                 (when (and (= "index" entry-type) sql (same-name? table-name (:table-name table)))
                   (when-let [index (try
                                      (sql/parse-create-index sql)
                                      (catch IllegalArgumentException _
                                        nil))] ; an index on an expression, which the parser doesn't follow
                     (when-let [key (when-not (:partial? index)
                                      (equality-key where (first (:columns index))))]
                       [entry key]))))
               schema)))

(defn- candidates
  "The rows that might match, as [rowid payload] pairs. With an index on a
  column the WHERE clause pins to one value, that's only the rows the index
  points at. Otherwise it's every row in the table."
  [db schema table where]
  (if-let [[index key] (usable-index schema table where)]
    (keep (fn [rowid]
            (when-let [payload (btree/find-row db (:root-page table) rowid)]
              [rowid payload]))
          (btree/search-index db (:root-page index) key))
    (btree/scan-table db (:root-page table))))

(defn run
  "Runs a parsed SELECT, printing the rows the way the sqlite3 shell would."
  [db {:keys [columns where limit] :as select}]
  (let [schema (database/schema db)
        table (or (first (filter #(and (= "table" (:type %)) (same-name? (:table-name %) (:table select)))
                                 schema))
                  (throw (error (str "no such table: " (:table select)))))
        definition (sql/parse-create-table (:sql table))
        columns (expand-star columns definition)]
    (doseq [column columns]
      (check-columns column definition))
    (when where
      (check-columns where definition))

    ;; COUNT(*) on its own: no need to look at the rows themselves.
    (let [counting? (boolean (some #(= :count-star (:type %)) columns))]
      (when (and counting? (> (count columns) 1))
        (throw (error "COUNT(*) can't be mixed with other columns here")))
      (if (and counting? (nil? where))
        (print (str (btree/count-rows db (:root-page table)) "\n"))
        (let [rows (cond->> (map (fn [[rowid payload]]
                                   {:rowid rowid
                                    :values (records/decode payload (:text-encoding db))
                                    :definition definition})
                                 (candidates db schema table where))
                     where (filter #(true-value? (evaluate where %)))
                     limit (take limit))]
          (print (if counting?
                   (str (count rows) "\n")
                   (str/join (map (fn [row]
                                    (str (str/join "|" (map #(values/format (evaluate % row)) columns)) "\n"))
                                  rows)))))))))
