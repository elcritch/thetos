(defn record-hit [state hit]
  (assoc state :hits (conj (:hits state) hit)))

(let [before {:hits [1 2]}
      after  (record-hit before 3)]
  [(:hits before) (:hits after)])
