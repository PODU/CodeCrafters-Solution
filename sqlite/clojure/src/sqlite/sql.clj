(ns sqlite.sql
  "A small hand-written SQL parser. It knows SELECT ... FROM ... WHERE ... LIMIT,
  plus enough of CREATE TABLE and CREATE INDEX to read the schema.

  Expressions are maps with a :type of
  - :column, with a :name
  - :literal, with a :value (nil, Long, Double or String)
  - :binary, with an :operator (\"AND\", \"OR\", \"=\", \"!=\", \"<\", ...), :left and :right
  - :count-star or :star"
  (:require [clojure.string :as str])
  (:import (java.util List Locale)))

(set! *warn-on-reflection* true)

;; A token is a map of :kind and :text. The kind is :word (a keyword or a bare
;; name), :quoted (a name in "", `` or [] quotes), :string, :number, :symbol or :end.

(defn- token [kind text]
  {:kind kind :text text})

(defn- is? [{:keys [kind ^String text]} ^String keyword]
  (boolean (and (#{:word :symbol} kind) (.equalsIgnoreCase text keyword))))

(defn- name-token? [{:keys [kind]}]
  (contains? #{:word :quoted} kind))

(defn- scan-while
  "The index of the first character from start on that doesn't pass pred."
  ^long [^String sql start pred]
  (loop [i (long start)]
    (if (and (< i (.length sql)) (pred (.charAt sql i)))
      (recur (inc i))
      i)))

(defn- quoted
  "Reads a quoted string or name whose opening quote is just before start.
  Returns [text index-after-the-closing-quote]."
  [^String sql start open]
  (let [n (.length sql)
        close (char (if (= open \[) \] open))
        text (StringBuilder.)]
    (loop [i (long start)]
      (when (>= i n)
        (throw (IllegalArgumentException. (str "unterminated " open " in: " sql))))
      (let [d (.charAt sql i)
            i (inc i)]
        (cond
          (not= d close) (do (.append text d) (recur i))
          ;; A doubled quote stands for one quote character.
          (and (not= close \]) (< i n) (= (.charAt sql i) close)) (do (.append text (char close)) (recur (inc i)))
          :else [(str text) i])))))

(defn- tokenize [^String sql]
  (let [n (.length sql)]
    (loop [i 0
           tokens []]
      (if (>= i n)
        (conj tokens (token :end ""))
        (let [c (.charAt sql i)]
          (cond
            (Character/isWhitespace c)
            (recur (inc i) tokens)

            (.startsWith sql "--" i)
            (let [end (.indexOf sql "\n" i)]
              (recur (if (neg? end) n end) tokens))

            (contains? #{\' \" \` \[} c)
            (let [[text i] (quoted sql (inc i) c)]
              (recur (long i) (conj tokens (token (if (= c \') :string :quoted) text))))

            (or (Character/isDigit c)
                (and (= c \.) (< (inc i) n) (Character/isDigit (.charAt sql (inc i)))))
            (let [end (scan-while sql i #(or (Character/isLetterOrDigit (char %)) (= % \.)))]
              (recur end (conj tokens (token :number (subs sql i end)))))

            (or (Character/isLetter c) (= c \_))
            (let [end (scan-while sql i #(or (Character/isLetterOrDigit (char %)) (= % \_) (= % \$)))]
              (recur end (conj tokens (token :word (subs sql i end)))))

            :else
            (let [two (if (< (inc i) n) (subs sql i (+ i 2)) "")]
              (if (contains? #{"<=" ">=" "<>" "!=" "=="} two)
                (recur (+ i 2) (conj tokens (token :symbol two)))
                (recur (inc i) (conj tokens (token :symbol (str c))))))))))))

;; A parser is a map of :tokens and :position, a volatile index into them.

(defn- parser [sql]
  {:tokens (tokenize sql) :position (volatile! 0)})

(defn- peek-token [{:keys [tokens position]}]
  (nth tokens @position))

(defn- advance! [{:keys [position]}]
  (vswap! position inc))

(defn- accept [parser text]
  (if (is? (peek-token parser) text)
    (do (advance! parser) true)
    false))

(defn- error [parser message]
  (let [{:keys [kind text]} (peek-token parser)
        near (if (= kind :end) "the end" (str "\"" text "\""))]
    (IllegalArgumentException. (str message " near " near))))

(defn- expect [parser ^String text]
  (when-not (accept parser text)
    (throw (error parser (str "expected " (.toUpperCase text Locale/ROOT))))))

(defn- expect-kind [parser kind]
  (let [token (peek-token parser)]
    (when (not= kind (:kind token))
      (throw (error parser (str "expected a " (name kind)))))
    (advance! parser)
    token))

(defn- parse-name [parser]
  (let [token (peek-token parser)]
    (when-not (or (name-token? token) (= :string (:kind token)))
      (throw (error parser "expected a name")))
    (advance! parser)
    (:text token)))

(defn- qualified-name
  "A name, possibly with a schema in front of it, as in main.apples."
  [parser]
  (let [name (parse-name parser)]
    (if (accept parser ".")
      (parse-name parser)
      name)))

(defn- skip-if-not-exists [parser]
  (when (accept parser "IF")
    (expect parser "NOT")
    (expect parser "EXISTS")))

(defn- finish [parser]
  (accept parser ";")
  (when (not= :end (:kind (peek-token parser)))
    (throw (error parser "unexpected text"))))

(defn- comma-separated
  "Calls parse at least once, and again after each comma. Returns the results."
  [parser parse]
  (loop [results [(parse)]]
    (if (accept parser ",")
      (recur (conj results (parse)))
      results)))

(defn- parse-number [^String text]
  (try
    (Long/parseLong text)
    (catch NumberFormatException _not-an-integer
      (Double/parseDouble text))))

(declare expression)

(defn- primary [parser]
  (let [{:keys [kind text]} (peek-token parser)]
    (cond
      (accept parser "(")
      (let [inner (expression parser)]
        (expect parser ")")
        inner)

      (accept parser "-")
      {:type :literal :value (- (parse-number (:text (expect-kind parser :number))))}

      (= kind :string)
      (do (advance! parser) {:type :literal :value text})

      (= kind :number)
      (do (advance! parser) {:type :literal :value (parse-number text)})

      (accept parser "NULL")
      {:type :literal :value nil}

      :else
      (let [column (parse-name parser)]
        ;; table.column: there's only ever one table, so drop its name
        {:type :column :name (if (accept parser ".") (parse-name parser) column)}))))

(def ^:private comparison-operators
  {"=" "=", "==" "=", "!=" "!=", "<>" "!=", "<=" "<=", ">=" ">=", "<" "<", ">" ">"})

;; Precedence, loosest first: OR, AND, comparisons.

(defn- comparison [parser]
  (let [left (primary parser)]
    (if-let [operator (some #(when (accept parser %) %) (keys comparison-operators))]
      {:type :binary :operator (comparison-operators operator) :left left :right (primary parser)}
      left)))

(defn- conjunction [parser]
  (loop [left (comparison parser)]
    (if (accept parser "AND")
      (recur {:type :binary :operator "AND" :left left :right (comparison parser)})
      left)))

(defn- expression [parser]
  (loop [left (conjunction parser)]
    (if (accept parser "OR")
      (recur {:type :binary :operator "OR" :left left :right (conjunction parser)})
      left)))

(defn- result-column [{:keys [tokens position] :as parser}]
  (cond
    (accept parser "*")
    {:type :star}

    (and (is? (peek-token parser) "COUNT") (is? (nth tokens (inc @position)) "("))
    (do (vswap! position + 2)
        (expect parser "*")
        (expect parser ")")
        {:type :count-star})

    :else
    (let [column (expression parser)]
      (when (accept parser "AS")
        (parse-name parser)) ; aliases don't show up in the output, so there's nothing to keep
      column)))

(defn parse-select
  "Returns a map of :columns, :table, :where (or nil) and :limit (or nil)."
  [sql]
  (let [parser (parser sql)
        _ (expect parser "SELECT")
        columns (comma-separated parser #(result-column parser))
        _ (expect parser "FROM")
        table (parse-name parser)
        where (when (accept parser "WHERE")
                (expression parser))
        limit (when (accept parser "LIMIT")
                (Long/parseLong (:text (expect-kind parser :number))))]
    (finish parser)
    {:columns columns :table table :where where :limit limit}))

(def ^:private table-constraints
  ["CONSTRAINT" "PRIMARY" "UNIQUE" "CHECK" "FOREIGN"])

(def ^:private column-constraints
  ["CONSTRAINT" "PRIMARY" "NOT" "NULL" "UNIQUE" "CHECK" "DEFAULT"
   "COLLATE" "REFERENCES" "GENERATED" "AS"])

(defn- one-of? [token keywords]
  (boolean (some #(is? token %) keywords)))

(defn- declared-type
  "The words after a column's name and before its first constraint, like \"VARCHAR ( 20 )\"."
  [definition]
  (->> (rest definition)
       (take-while #(not (one-of? % column-constraints)))
       (map :text)
       (str/join " ")))

(defn- definition-tokens
  "The tokens of one column or constraint definition, up to the comma or bracket that ends it."
  [parser]
  (loop [definition []
         depth 0]
    (let [token (peek-token parser)]
      (cond
        (= :end (:kind token))
        (throw (IllegalArgumentException. "CREATE TABLE ended early"))

        (and (zero? depth) (or (is? token ",") (is? token ")")))
        (if (empty? definition)
          (throw (IllegalArgumentException. "empty column definition"))
          definition)

        :else
        (do (advance! parser)
            (recur (conj definition token)
                   (if (is? token "(")
                     (inc depth)
                     (if (is? token ")") (dec depth) depth))))))))

(defn- ascending-primary-key? [definition]
  (let [size (count definition)]
    (boolean (some (fn [i]
                     (and (is? (nth definition i) "PRIMARY")
                          (is? (nth definition (inc i)) "KEY")
                          (not (and (< (+ i 2) size) (is? (nth definition (+ i 2)) "DESC")))))
                   (range 1 (dec size))))))

(defn parse-create-table
  "CREATE TABLE name (column type constraints..., table constraints...)
  Constraints are skipped, except to spot the INTEGER PRIMARY KEY.

  Returns a map of :name, :columns (in the order they're stored), :types (the
  declared types, \"\" if none) and :rowid-alias. That's the index of the
  INTEGER PRIMARY KEY column, or -1. That column is stored as NULL, because
  its real value is the rowid."
  [sql]
  (let [parser (parser sql)]
    (expect parser "CREATE")
    (when-not (accept parser "TEMP")
      (accept parser "TEMPORARY"))
    (expect parser "TABLE")
    (skip-if-not-exists parser)
    (let [table-name (qualified-name parser)]
      (expect parser "(")
      (loop [columns []
             types []
             rowid-alias -1
             integer-columns #{}]
        (let [definition (definition-tokens parser)
              first-token (first definition)
              [columns types rowid-alias integer-columns]
              (if (one-of? first-token table-constraints)
                ;; A table constraint. PRIMARY KEY (x) makes x the rowid, if x is an INTEGER column.
                (let [key-column (:text (get definition 3))]
                  [columns
                   types
                   (if (and (is? first-token "PRIMARY")
                            (= 5 (count definition))
                            (contains? integer-columns key-column))
                     (long (.indexOf ^List columns key-column))
                     rowid-alias)
                   integer-columns])
                (let [column (:text first-token)
                      columns (conj columns column)
                      integer-type? (and (> (count definition) 1) (is? (nth definition 1) "INTEGER"))]
                  [columns
                   (conj types (declared-type definition))
                   (if (and integer-type? (ascending-primary-key? definition))
                     (dec (count columns))
                     rowid-alias)
                   (cond-> integer-columns integer-type? (conj column))]))]
          (if (accept parser ",")
            (recur columns types (long rowid-alias) integer-columns)
            {:name table-name :columns columns :types types :rowid-alias rowid-alias}))))))

(defn real?
  "SQLite stores a whole-number REAL as an integer to save space, and
  turns it back into a REAL when reading. A column has REAL affinity
  when its type mentions REAL, FLOA or DOUB, and not INT.
  https://www.sqlite.org/datatype3.html#determination_of_column_affinity"
  [{:keys [types]} column]
  (let [type (.toUpperCase ^String (nth types column) Locale/ROOT)]
    (and (not-any? #(str/includes? type %) ["INT" "CHAR" "CLOB" "TEXT" "BLOB"])
         (boolean (some #(str/includes? type %) ["REAL" "FLOA" "DOUB"])))))

(defn parse-create-index
  "CREATE [UNIQUE] INDEX [IF NOT EXISTS] name ON table (column [COLLATE x] [ASC|DESC], ...)

  Returns a map of :name, :table, :columns and :partial?, which means the index
  has a WHERE clause of its own, so it only covers some rows."
  [sql]
  (let [parser (parser sql)]
    (expect parser "CREATE")
    (accept parser "UNIQUE")
    (expect parser "INDEX")
    (skip-if-not-exists parser)
    (let [index-name (qualified-name parser)
          _ (expect parser "ON")
          table (parse-name parser)
          _ (expect parser "(")
          columns (comma-separated parser
                                   (fn []
                                     (let [column (parse-name parser)]
                                       (when (accept parser "COLLATE")
                                         (parse-name parser))
                                       (when-not (accept parser "ASC")
                                         (accept parser "DESC"))
                                       column)))]
      (expect parser ")")
      {:name index-name :table table :columns columns :partial? (accept parser "WHERE")})))
