@IsTest
private class ProviderCsvMappingTest {

    private static ProviderCsvMapping.MappedRow mapWith(String header, String value) {
        Map<String, String> row = ProviderTestDataFactory.createValidRow();
        row.put(header, value);
        return ProviderCsvMapping.mapRow(row);
    }

    private static void assertDropped(String header, String value, Schema.SObjectField field) {
        ProviderCsvMapping.MappedRow mapped = mapWith(header, value);

        Assert.isFalse(mapped.valuesByField.containsKey(field), header + ' "' + value + '" should be dropped');
        Assert.areEqual(1, mapped.warnings.size(), 'One warning for the dropped value: ' + mapped.warnings);
        Assert.isTrue(mapped.warnings[0].column.contains(header), 'Warning names the header');
    }

    // ─── Valid values ──────────────────────────────────────────────────

    @IsTest
    static void shouldNormalizeValidValues_WhenRowIsValid() {
        Test.startTest();
        ProviderCsvMapping.MappedRow mapped = ProviderCsvMapping.mapRow(ProviderTestDataFactory.createValidRow());
        Test.stopTest();

        Map<Schema.SObjectField, Object> values = mapped.valuesByField;
        Assert.areEqual(0, mapped.warnings.size(), 'A valid row has no warnings: ' + mapped.warnings);
        Assert.areEqual('Dr.', values.get(Account.Salutation), 'Picklist value takes the defined casing');
        Assert.areEqual('(303) 555-0142', values.get(Account.Phone), 'Phone is formatted');
        Assert.areEqual('(303) 555-0143', values.get(Account.Fax), 'Leading country code 1 is removed');
        Assert.areEqual('912-34-5678', values.get(Account.Social_Security_Number_Provider__pc), 'SSN is formatted');
        Assert.areEqual(Date.newInstance(1980, 4, 17), values.get(Account.PersonBirthdate), 'DOB is parsed');
        Assert.areEqual('CO', values.get(Account.PersonMailingState), 'State is upper-cased');
        Assert.areEqual('100 Main St\nSuite 200', values.get(Account.PersonMailingStreet), 'Address lines are joined');
        Assert.areEqual('200 Oak Ave', values.get(Account.BillingStreet), 'A blank second line is omitted');
        Assert.areEqual('80202-1234', values.get(Account.PersonMailingPostalCode), 'ZIP+4 is accepted');
        Assert.areEqual('Female', values.get(Account.PersonGender), 'Gender takes the defined casing');
        Assert.areEqual('She/Her', values.get(Account.PersonPronouns), 'Pronouns are mapped');
        Assert.areEqual('Polish', values.get(Account.Primary_Language__c), 'Primary language is mapped');
        Assert.areEqual('Spanish;German', values.get(Account.Secondary_Languages__c), 'Secondary languages are split, matched and re-joined');
        Assert.areEqual('MCD12345', values.get(Account.Medicaid_ID__pc), 'Medicaid ID is mapped');
    }

    @IsTest
    static void shouldIgnoreBlanksAndRepeats_InMultiPicklist() {
        Test.startTest();
        ProviderCsvMapping.MappedRow mapped = mapWith('Secondary Provider Language(s)', 'polish; ;POLISH;Spanish;');
        Test.stopTest();

        Assert.areEqual('Polish;Spanish', mapped.valuesByField.get(Account.Secondary_Languages__c), 'Each value once, in file order');
    }

    @IsTest
    static void shouldDropWholeMultiPicklist_WhenAnyValueNotAllowed() {
        assertDropped('Secondary Provider Language(s)', 'Spanish;Klingon', Account.Secondary_Languages__c);
    }

    @IsTest
    static void shouldDropPicklist_WhenGenderNotAnAllowedValue() {
        assertDropped('Gender Identification', 'Prefer not to say', Account.PersonGender);
    }

    @IsTest
    static void shouldCompareMultiPicklistsIgnoringOrderAndCase() {
        Test.startTest();
        Boolean same = ProviderCsvMapping.isSameValue(ProviderCsvMapping.ValueType.MULTI_PICKLIST, 'Spanish;Polish', 'polish;spanish');
        Boolean different = ProviderCsvMapping.isSameValue(ProviderCsvMapping.ValueType.MULTI_PICKLIST, 'Spanish', 'Spanish;Polish');
        Test.stopTest();

        Assert.isTrue(same, 'Order and case are not changes');
        Assert.isFalse(different, 'An added language is a change');
    }

    @IsTest
    static void shouldPassRawKeysThrough() {
        Map<String, String> row = ProviderTestDataFactory.createValidRow();
        row.put(ProviderCsvMapping.UNIQUE_ID_HEADER, ' P000000001abc ');
        row.put(ProviderCsvMapping.NPI_HEADER, ' 1234567890 ');

        Test.startTest();
        ProviderCsvMapping.MappedRow mapped = ProviderCsvMapping.mapRow(row);
        Test.stopTest();

        Assert.areEqual('P000000001abc', mapped.uniqueId, 'Unique ID is trimmed but otherwise unchanged');
        Assert.areEqual('1234567890', mapped.npi, 'NPI is passed through even when invalid; the matcher reports it');
    }

    @IsTest
    static void shouldMapGenderAffirmingCare_ToHealthcareProvider() {
        Test.startTest();
        ProviderCsvMapping.MappedRow mapped = mapWith('Provider Attests to Providing Gender Affirming Care?', 'yes');
        Test.stopTest();

        Assert.areEqual(
            'Yes',
            mapped.healthcareProviderValuesByField.get(HealthcareProvider.Offers_Offered_Gender_Affirming_Services__c),
            'Picklist value takes the defined casing'
        );
        Assert.isFalse(
            mapped.valuesByField.containsKey(HealthcareProvider.Offers_Offered_Gender_Affirming_Services__c),
            'Not an Account value'
        );
    }

    @IsTest
    static void shouldDropGenderAffirmingCare_WhenNotYesOrNo() {
        ProviderCsvMapping.MappedRow mapped = mapWith('Provider Attests to Providing Gender Affirming Care?', 'Maybe');

        Assert.isTrue(mapped.healthcareProviderValuesByField.isEmpty(), 'Dropped');
        Assert.areEqual(1, mapped.warnings.size(), 'One warning: ' + mapped.warnings);
    }

    @IsTest
    static void shouldMapCredentialingDates() {
        Map<String, String> row = ProviderTestDataFactory.createValidRow();
        row.put('Initial Credentialing Date', '3/1/2020');
        row.put('Last Credentialing Date', '03/01/2023');

        Test.startTest();
        ProviderCsvMapping.MappedRow mapped = ProviderCsvMapping.mapRow(row);
        Test.stopTest();

        Assert.areEqual(Date.newInstance(2020, 3, 1), mapped.valuesByField.get(Account.Initial_Credentialing_Approval__pc), 'Initial date');
        Assert.areEqual(Date.newInstance(2023, 3, 1), mapped.valuesByField.get(Account.Last_Credentialing_Approval_Date__pc), 'Last date');
    }

    @IsTest
    static void shouldDropCredentialingDate_WhenInFuture() {
        String nextYear = '01/01/' + (Date.today().year() + 1);
        assertDropped('Last Credentialing Date', nextYear, Account.Last_Credentialing_Approval_Date__pc);
    }

    @IsTest
    static void shouldAcceptAnyRealDate_ForDateType() {
        ProviderCsvMapping.FieldMapping mapping = new ProviderCsvMapping.FieldMapping(
            'Some Date', HealthcarePractitionerFacility.TerminationDate,
            ProviderCsvMapping.ValueType.ANY_DATE, ProviderCsvMapping.UpdatePolicy.OVERWRITE
        );
        Integer nextYear = Date.today().year() + 1;

        Test.startTest();
        ProviderCsvMapping.CheckedValue future = ProviderCsvMapping.check(mapping, '1/15/' + nextYear);
        ProviderCsvMapping.CheckedValue past = ProviderCsvMapping.check(mapping, '01/15/2020');
        ProviderCsvMapping.CheckedValue invalid = ProviderCsvMapping.check(mapping, '02/30/2020');
        Test.stopTest();

        Assert.areEqual(Date.newInstance(nextYear, 1, 15), future.value, 'A future date is accepted');
        Assert.areEqual(Date.newInstance(2020, 1, 15), past.value, 'A past date is accepted');
        Assert.isNull(invalid.value, 'An impossible date is rejected');
        Assert.areEqual('not a valid MM/DD/YYYY date', invalid.invalidReason, 'Reason');
    }

    @IsTest
    static void shouldInvertAnswer_ForYesNoInvertedType() {
        ProviderCsvMapping.FieldMapping mapping = new ProviderCsvMapping.FieldMapping(
            'Include in Directory?', HealthcarePractitionerFacility.Exclude_From_Directory__c,
            ProviderCsvMapping.ValueType.YES_NO_INVERTED, ProviderCsvMapping.UpdatePolicy.OVERWRITE
        );

        Test.startTest();
        ProviderCsvMapping.CheckedValue yes = ProviderCsvMapping.check(mapping, 'YES');
        ProviderCsvMapping.CheckedValue no = ProviderCsvMapping.check(mapping, 'no');
        ProviderCsvMapping.CheckedValue invalid = ProviderCsvMapping.check(mapping, 'Y');
        Test.stopTest();

        Assert.areEqual(false, yes.value, '"Yes" is stored as false');
        Assert.areEqual(true, no.value, '"No" is stored as true');
        Assert.isNull(invalid.value, 'Only Yes or No');
        Assert.areEqual('not Yes or No', invalid.invalidReason, 'Reason');
    }

    @IsTest
    static void shouldApplyUpdatePolicies_InMayWrite() {
        ProviderCsvMapping.FieldMapping overwrite = new ProviderCsvMapping.FieldMapping(
            'A', Account.Phone, ProviderCsvMapping.ValueType.PHONE, ProviderCsvMapping.UpdatePolicy.OVERWRITE
        );
        ProviderCsvMapping.FieldMapping fillIfBlank = new ProviderCsvMapping.FieldMapping(
            'B', Account.NPI__c, ProviderCsvMapping.ValueType.NPI, ProviderCsvMapping.UpdatePolicy.FILL_IF_BLANK
        );
        ProviderCsvMapping.FieldMapping insertOnly = new ProviderCsvMapping.FieldMapping(
            'C', Account.Fax, ProviderCsvMapping.ValueType.PHONE, ProviderCsvMapping.UpdatePolicy.INSERT_ONLY
        );

        Assert.isTrue(ProviderCsvMapping.mayWrite(overwrite, 'x', false), 'OVERWRITE writes over a value');
        Assert.isTrue(ProviderCsvMapping.mayWrite(fillIfBlank, ' ', false), 'FILL_IF_BLANK writes over a blank');
        Assert.isFalse(ProviderCsvMapping.mayWrite(fillIfBlank, 'x', false), 'FILL_IF_BLANK keeps a value');
        Assert.isTrue(ProviderCsvMapping.mayWrite(insertOnly, null, true), 'INSERT_ONLY writes on a new Provider');
        Assert.isFalse(ProviderCsvMapping.mayWrite(insertOnly, null, false), 'INSERT_ONLY never changes an existing one');
    }

    @IsTest
    static void shouldMapValidNpi() {
        Test.startTest();
        ProviderCsvMapping.MappedRow mapped = mapWith(ProviderCsvMapping.NPI_HEADER, ProviderTestDataFactory.NPI_1);
        Test.stopTest();

        Assert.areEqual(ProviderTestDataFactory.NPI_1, mapped.valuesByField.get(Account.NPI__c), 'NPI is mapped');
    }

    @IsTest
    static void shouldIgnoreBlankAndMissingValues_WithoutWarnings() {
        Map<String, String> row = new Map<String, String>{ 'Last Name' => 'Only', 'Provider Phone' => '   ' };

        Test.startTest();
        ProviderCsvMapping.MappedRow mapped = ProviderCsvMapping.mapRow(row);
        Test.stopTest();

        Assert.areEqual(new Set<Schema.SObjectField>{ Account.LastName }, mapped.valuesByField.keySet(), 'Only Last Name is mapped');
        Assert.areEqual(0, mapped.warnings.size(), 'Blank or missing values are not warnings');
    }

    @IsTest
    static void shouldThrow_WhenRowNull() {
        Test.startTest();
        try {
            ProviderCsvMapping.mapRow(null);
            Assert.fail('Expected IllegalArgumentException');
        } catch (IllegalArgumentException e) {
            Assert.isTrue(e.getMessage().contains('null'), 'Message explains the null row');
        }
        Test.stopTest();
    }

    @IsTest
    static void shouldReadSpecialtyCodes() {
        Test.startTest();
        String labelled = ProviderCsvMapping.specialtyCode('Family Medicine Physician:207Q00000X');
        String colonsInLabel = ProviderCsvMapping.specialtyCode('Label: with: colons : 207R00000X ');
        String bare = ProviderCsvMapping.specialtyCode(' 207Q00000X ');
        String labelOnly = ProviderCsvMapping.specialtyCode('Cardiology:');
        String blank = ProviderCsvMapping.specialtyCode('  ');
        Test.stopTest();

        Assert.areEqual('207Q00000X', labelled, 'Code after the separator');
        Assert.areEqual('207R00000X', colonsInLabel, 'Code after the last separator, trimmed');
        Assert.areEqual('207Q00000X', bare, 'A bare code is the code');
        Assert.areEqual('', labelOnly, 'A label without a code is empty, not blank');
        Assert.isNull(blank, 'Blank is null');
    }

    @IsTest
    static void shouldDropSecondarySpecialty_WhenSameAsPrimary() {
        Map<String, String> row = ProviderTestDataFactory.createValidRow();
        row.put(ProviderCsvMapping.PRIMARY_SPECIALTY_HEADER, 'A:207Q00000X');
        row.put(ProviderCsvMapping.SECONDARY_SPECIALTY_HEADER, 'B:207Q00000X');

        Test.startTest();
        ProviderCsvMapping.MappedRow mapped = ProviderCsvMapping.mapRow(row);
        Test.stopTest();

        Assert.areEqual('207Q00000X', mapped.primarySpecialtyCode, 'Primary read');
        Assert.isNull(mapped.secondarySpecialtyCode, 'Same as primary: only the primary counts');
    }

    // ─── Invalid values are dropped with a warning ─────────────────────

    @IsTest
    static void shouldDropPhone_WhenTooFewDigits() {
        assertDropped('Provider Phone', '555-0142', Account.Phone);
    }

    @IsTest
    static void shouldDropPhone_WhenLettersPresent() {
        assertDropped('Provider Phone', '303-555-CALL', Account.Phone);
    }

    @IsTest
    static void shouldDropEmail_WhenNoAtSign() {
        assertDropped('Provider Email', 'jane.example.com', Account.PersonEmail);
    }

    @IsTest
    static void shouldDropDate_WhenIsoFormat() {
        assertDropped('Date of Birth', '1980-04-17', Account.PersonBirthdate);
    }

    @IsTest
    static void shouldDropDate_WhenImpossible() {
        assertDropped('Date of Birth', '02/30/1980', Account.PersonBirthdate);
    }

    @IsTest
    static void shouldDropDate_WhenInFuture() {
        Date tomorrow = Date.today().addDays(1);
        assertDropped('Date of Birth', String.valueOf(tomorrow.month()) + '/' + tomorrow.day() + '/' + tomorrow.year(), Account.PersonBirthdate);
    }

    @IsTest
    static void shouldDropSsn_WhenNeverIssuedPattern() {
        assertDropped('Social Security Number', '000-00-0000', Account.Social_Security_Number_Provider__pc);
    }

    @IsTest
    static void shouldDropSsn_WhenNotNumeric() {
        assertDropped('Social Security Number', '12345678A', Account.Social_Security_Number_Provider__pc);
    }

    @IsTest
    static void shouldNotIncludeValue_InWarnings() {
        Test.startTest();
        ProviderCsvMapping.MappedRow mapped = mapWith('Social Security Number', '666-12-3456');
        Test.stopTest();

        Assert.isFalse(mapped.warnings[0].message.contains('666'), 'Sensitive values are not echoed in warnings');
    }

    @IsTest
    static void shouldDropState_WhenFullName() {
        assertDropped('Provider Mailing State', 'Colorado', Account.PersonMailingState);
    }

    @IsTest
    static void shouldDropZip_WhenFourDigits() {
        assertDropped('Provider Mailing Zip', '8020', Account.PersonMailingPostalCode);
    }

    @IsTest
    static void shouldDropPicklist_WhenNotAnAllowedValue() {
        assertDropped('Salutation', 'Captain', Account.Salutation);
    }

    @IsTest
    static void shouldDropNpi_WhenCheckDigitInvalid() {
        assertDropped(ProviderCsvMapping.NPI_HEADER, '1234567890', Account.NPI__c);
    }

    @IsTest
    static void shouldDropText_WhenLongerThanField() {
        assertDropped('Medicare ID', 'X'.repeat(21), Account.Medicare_ID__c);
    }

    // ─── Update support ────────────────────────────────────────────────

    @IsTest
    static void shouldExposeOnlyUpdatableFields() {
        Test.startTest();
        Set<String> fieldNames = ProviderCsvMapping.getUpdatableFieldNames();
        Test.stopTest();

        Assert.areEqual(
            new Set<String>{
                'NPI__c', 'Phone', 'PersonEmail', 'PersonGender', 'PersonPronouns', 'Primary_Language__c', 'Secondary_Languages__c',
                'Initial_Credentialing_Approval__pc', 'Last_Credentialing_Approval_Date__pc', 'Fax',
                'PersonMailingStreet', 'PersonMailingCity', 'PersonMailingState', 'PersonMailingPostalCode',
                'BillingStreet', 'BillingCity', 'BillingState', 'BillingPostalCode'
            },
            fieldNames,
            'Only NPI, contact details, gender, pronouns, languages, addresses and credentialing dates can change'
        );
    }

    @IsTest
    static void shouldComparePhonesByDigits() {
        Test.startTest();
        Boolean same = ProviderCsvMapping.isSameValue(ProviderCsvMapping.ValueType.PHONE, '303.555.0142', '(303) 555-0142');
        Boolean different = ProviderCsvMapping.isSameValue(ProviderCsvMapping.ValueType.PHONE, '303.555.0142', '(303) 555-0143');
        Test.stopTest();

        Assert.isTrue(same, 'Formatting differences are not changes');
        Assert.isFalse(different, 'Different digits are a change');
    }

    @IsTest
    static void shouldCompareEmailsIgnoringCase() {
        Test.startTest();
        Boolean same = ProviderCsvMapping.isSameValue(ProviderCsvMapping.ValueType.EMAIL, 'Jane@Example.com', 'jane@example.com');
        Test.stopTest();

        Assert.isTrue(same, 'Email case is not a change');
    }

    @IsTest
    static void shouldTreatNullAsDifferentFromValue() {
        Test.startTest();
        Boolean same = ProviderCsvMapping.isSameValue(ProviderCsvMapping.ValueType.TEXT, null, 'value');
        Test.stopTest();

        Assert.isFalse(same, 'A blank stored value differs from an incoming value');
    }

    @IsTest
    static void shouldKnowEveryColumnItReads() {
        Set<String> known = new ProviderIntakeService.Processor().knownHeaders();

        Assert.isTrue(known.containsAll(new ProviderIntakeService.Processor().requiredHeaders()), 'Required columns are known');
        for (List<ProviderCsvMapping.FieldMapping> mappings : new List<List<ProviderCsvMapping.FieldMapping>>{
            ProviderCsvMapping.MAPPINGS, ProviderCsvMapping.HEALTHCARE_PROVIDER_MAPPINGS
        }) {
            for (ProviderCsvMapping.FieldMapping mapping : mappings) {
                Assert.isTrue(known.containsAll(mapping.headers), 'Mapped column is known: ' + mapping.headers);
            }
        }
        Assert.isTrue(known.contains('Provider Mailing Address Line 2'), 'Both street lines are known');
        Assert.isTrue(known.contains(ProviderCsvMapping.PRIMARY_SPECIALTY_HEADER), 'Primary specialty is known');
        Assert.isTrue(known.contains(ProviderCsvMapping.SECONDARY_SPECIALTY_HEADER), 'Secondary specialty is known');
        Assert.isFalse(known.contains('Provider Effective Date'), 'An unmapped column is not known');
        Assert.isFalse(known.contains('last name'), 'Matching is case-sensitive');
    }
}
