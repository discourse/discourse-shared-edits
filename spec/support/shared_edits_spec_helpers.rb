# frozen_string_literal: true

module SharedEditsSpecHelpers
  def self.rich_update_from_state(state_b64, text)
    DiscourseSharedEdits::Yjs::LOCK.synchronize do
      context = DiscourseSharedEdits::Yjs.context
      context.eval(<<~JS)
        function sharedEditsSpecRichUpdate(state, text) {
          const doc = createDocFromState(state);
          const stateVector = YRef.encodeStateVector(doc);
          const paragraph = new YRef.XmlElement("paragraph");
          paragraph.insert(0, [new YRef.XmlText(text)]);
          doc.getXmlFragment("prosemirror").insert(0, [paragraph]);
          return Array.from(YRef.encodeStateAsUpdate(doc, stateVector));
        }
      JS
      bytes =
        context.call("sharedEditsSpecRichUpdate", Base64.strict_decode64(state_b64).bytes, text)
      Base64.strict_encode64(bytes.pack("C*"))
    end
  end
end
